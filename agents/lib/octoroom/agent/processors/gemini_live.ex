defmodule Octoroom.Agent.Processors.GeminiLive do
  @moduledoc """
  Gemini Live speech-to-speech as one stage: `InputAudio` in (16 kHz),
  `OutputAudio` out (24 kHz). The model does its own turn-taking. When it
  reports that someone talked over it, this stage pushes an `Interruption`.
  When its reply is done generating, it pushes an `AssistantMessage`, though
  the audio may play for a while yet.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:connecting`, `{:ready, :idle}`, `{:ready, :generating}`,
  `{:ready, :discarding}`, and `{:ready, :self_interrupting}`.

  Turns from the agent come in as text: a `Transcription` (typed by a
  participant, sent as `[speaker] text`), a `Prompt` (from the app), and
  `LLMText` (`Octoroom.Agent.say/3`, which asks the model to say it word for
  word: close, but it's the model's voice saying it, not text-to-speech).

  An `Interruption` from elsewhere (the agent's, for a typed turn or
  `interrupt/2`) drops the rest of the reply being generated; the model
  isn't told, so it thinks it was heard. Gemini doesn't know when its audio
  has played either, so this stage also notifies `:user_speaking` when it
  hears someone start a turn: the agent interrupts if its reply is still
  playing.

  Tool calls run in tasks of their own, which interruptions don't kill, and
  their results go back to the model. Their context's `speaker` is the
  participant who typed the last turn, or nil for speech (the model hears
  everyone mixed).

  Conversation items go to the owner (`Octoroom.Agent.ConversationEvents`):
  the model's transcripts of what it heard and what it said. User items
  have no `speaker` unless typed.

  Options: `:model` (needed, such as `"gemini-3.1-flash-live-preview"`),
  `:voice`, `:api_key` (default `GOOGLE_API_KEY`, then `GEMINI_API_KEY`),
  `:context_window_compression` (`false` to disable, or
  `[trigger_tokens: ..., target_tokens: ...]`; defaults to `104_857` / `52_428`),
  `:input_audio_transcription` (default `true`), `:output_audio_transcription`
  (default `true`), `:response_modalities` (default `["AUDIO"]`), and,
  defaulting to the runner context's, `:instructions`, `:initial_prompt`,
  `:initial_say`,
  `:tools` and `:context`. The socket starts only under a runner; for tests,
  pass `send: fn message -> ... end` to capture what would go to Gemini, and
  feed its events with `{:gemini_live_socket, event}` messages.
  """

  use Octoroom.Agent.Processor.StateMachine

  require Logger

  alias Octoroom.Agent.ConversationEvents
  alias Octoroom.Agent.GeminiLive.{Protocol, WebSocket}
  alias Octoroom.Agent.Restore
  alias Octoroom.Agent.ToolAdapters.Gemini, as: GeminiTools
  alias Octoroom.Agent.ToolExecutor
  alias Octoroom.Agent.ToolResult

  @initial_prompt_delay_ms 1_000
  # How long without input audio before the model is told the stream paused
  # (everyone muted), so it doesn't wait for the rest of a sentence.
  @audio_end_ms 200

  @impl true
  def init(opts, ctx) do
    case Keyword.get(opts, :model) do
      model when is_binary(model) -> start(model, opts, ctx)
      _none -> {:error, {:no_model, __MODULE__}}
    end
  end

  defp start(model, opts, ctx) do
    tools = Keyword.get(opts, :tools, Map.get(ctx, :tools, []))

    instructions = Keyword.get(opts, :instructions, Map.get(ctx, :instructions))
    restore = Restore.normalize(Keyword.get(opts, :restore, Map.get(ctx, :restore, true)))
    resume = if restore.enabled?, do: Map.get(ctx, :resume) || %{}, else: %{}
    handle = if restore.session, do: resume[:handle]

    if Keyword.has_key?(opts, :context_window_compression) do
      Protocol.context_window_compression(opts[:context_window_compression])
    end

    voice = Keyword.get(opts, :voice, Protocol.default_voice())

    setup =
      [
        model: model,
        voice: voice,
        system_instruction: instructions,
        tools: GeminiTools.to_declarations(tools)
      ] ++
        Keyword.take(opts, [
          :context_window_compression,
          :input_audio_transcription,
          :output_audio_transcription,
          :response_modalities
        ])

    # A new session after a restart: the model is told what was said and what tools returned.
    fallback_setup =
      Keyword.put(
        setup,
        :system_instruction,
        Restore.with_transcript(
          instructions,
          resume[:items],
          resume[:tool_results],
          restore,
          resume != %{}
        )
      )

    data = %{
      send: Keyword.get(opts, :send),
      model: model,
      voice: voice,
      telemetry: Map.get(ctx, :telemetry, %{}),
      connect_started_at: now(),
      user_turn: nil,
      response: nil,
      socket: nil,
      # Where tool tasks send their results: the runner, or a test.
      reply_to: Map.get(ctx, :runner) || self(),
      tools: tools,
      context: Keyword.get(opts, :context, Map.get(ctx, :context, %{})) || %{},
      initial_prompt: Keyword.get(opts, :initial_prompt, Map.get(ctx, :initial_prompt)),
      initial_say: Keyword.get(opts, :initial_say, Map.get(ctx, :initial_say)),
      started?: false,
      sent_initial?: false,
      # Someone's turn is being transcribed: `:user_speaking` went out.
      hearing?: false,
      model_text: "",
      last_audio_at: nil,
      audio_end_timer?: false,
      # Video sources seen recently: source => %{at, track_source, participant_id}.
      video_sources: %{},
      active_speaker_id: nil,
      last_video_sent_at: nil,
      min_video_interval_ms: Keyword.get(opts, :min_video_interval_ms, 900),
      video_ttl_ms: Keyword.get(opts, :video_ttl_ms, 5_000),
      clock: Keyword.get(opts, :clock, &now/0),
      owner: Map.get(ctx, :owner),
      conversation_events: ConversationEvents.new()
    }

    case ctx do
      %{runner: runner} when is_pid(runner) and is_nil(data.send) ->
        with {:ok, api_key} <- api_key(opts),
             {:ok, socket} <-
               WebSocket.start_link(
                 api_key: api_key,
                 parent: runner,
                 handle: handle,
                 setup: if(handle, do: setup, else: fallback_setup),
                 fallback_setup: fallback_setup
               ) do
          {:ok, :connecting, %{data | socket: socket}}
        end

      _test ->
        # What it would connect with, for tests that pass `send:`.
        connect = [handle: handle, fallback_setup: fallback_setup]
        send_gemini(data, {:connect, connect})
        {:ok, :connecting, data}
    end
  end

  defp api_key(opts) do
    key =
      Keyword.get(opts, :api_key) || System.get_env("GOOGLE_API_KEY") ||
        System.get_env("GEMINI_API_KEY")

    if is_binary(key) and key != "",
      do: {:ok, key},
      else: {:error, {:missing_env, "GOOGLE_API_KEY"}}
  end

  @impl true
  def state_enter({:ready, _}, :connecting, data) do
    {:keep_state, %{data | hearing?: false, audio_end_timer?: false},
     [
       {:cancel_timer, :initial_say},
       {:cancel_timer, :initial_prompt},
       {:cancel_timer, :audio_end}
     ]}
  end

  def state_enter(_old, _new, _data), do: :keep_state_and_data

  # -- Frames from the agent --

  @impl true
  def handle_event(%Frames.InputAudio{audio: audio}, state, data) do
    if ready?(state), do: send_gemini(data, {:audio, audio})
    data = %{data | last_audio_at: now()}

    if data.audio_end_timer?,
      do: {:keep_state, data},
      else: {:keep_state, %{data | audio_end_timer?: true}, [{:timer, :audio_end, @audio_end_ms}]}
  end

  def handle_event(%Frames.InputImage{image: image, source: source} = frame, state, data)
      when is_binary(image) do
    ts = data.clock.()

    entry = %{
      at: ts,
      track_source: frame.track_source || video_track_source(source),
      participant_id: video_participant_id(source)
    }

    video_sources =
      data.video_sources
      |> Map.put(source, entry)
      |> Map.filter(fn {_k, v} -> ts - v.at <= data.video_ttl_ms end)

    data = %{data | video_sources: video_sources}
    preferred = preferred_video_source(video_sources, data.active_speaker_id)

    can_send? =
      preferred == source and
        ready?(state) and
        (data.last_video_sent_at == nil or
           ts - data.last_video_sent_at >= data.min_video_interval_ms)

    if can_send? do
      send_gemini(data, {:video, image, mime_type: frame.mime_type || "image/jpeg"})
      {:keep_state, %{data | last_video_sent_at: ts}}
    else
      {:keep_state, data}
    end
  end

  def handle_event(%Frames.VideoInactive{source: source}, _state, data),
    do: {:keep_state, %{data | video_sources: Map.delete(data.video_sources, source)}}

  def handle_event(%Frames.Start{} = frame, state, data) do
    data = %{data | started?: true}
    {:keep_state, data, [{:push, frame, :downstream} | initial_timer(state, data)]}
  end

  # Our own pushed Interruption looped back: clear self-interrupting phase.
  def handle_event(%Frames.Interruption{} = frame, {:ready, :self_interrupting}, data),
    do: {:next_state, {:ready, :idle}, data, [{:push, frame, :downstream}]}

  # External interruption while generating: commit once and discard trailing output.
  def handle_event(%Frames.Interruption{} = frame, {:ready, :generating}, data) do
    data = data |> emit_response_stop(:interrupted) |> commit_assistant(:interrupted)
    {:next_state, {:ready, :discarding}, data, [{:push, frame, :downstream}]}
  end

  def handle_event(%Frames.Interruption{} = frame, _state, data),
    do: {:keep_state, data, [{:push, frame, :downstream}]}

  # A typed turn: who said it, for the model and for tools.
  def handle_event(%Frames.Transcription{text: text} = frame, state, data)
      when is_binary(text) do
    message = if frame.speaker, do: "[#{frame.speaker}] #{text}", else: text
    send_gemini(data, {:text, message})

    extra =
      Map.reject(%{speaker: frame.speaker, source: frame.source}, fn {_k, v} -> is_nil(v) end)

    ts = now()

    user_turn = %{
      started_at: ts,
      last_at: ts,
      text: text,
      speaker: frame.speaker,
      source: frame.source,
      typed?: true
    }

    data =
      data
      |> Map.put(:user_turn, user_turn)
      |> ConversationEvents.commit(:user, :completed)
      |> ConversationEvents.replace(:user, text)
      |> ConversationEvents.commit(:user, :completed, extra)

    maybe_clear_discard(state, data, [])
  end

  def handle_event(%Frames.Prompt{text: text}, state, data) do
    send_gemini(data, {:text, "[From the app, not said by anyone on the call] " <> text})
    maybe_clear_discard(state, data, [{:notify, {:status, "Thinking"}}])
  end

  def handle_event(%Frames.LLMText{text: text}, state, data) do
    send_gemini(
      data,
      {:text, "[From the app] Say this, word for word, and nothing else: " <> inspect(text)}
    )

    maybe_clear_discard(state, data, [])
  end

  def handle_event(%module{}, _state, _data)
      when module in [Frames.LLMResponseStart, Frames.LLMResponseEnd],
      do: :keep_state_and_data

  # -- Timers --

  def handle_event({:timer, :initial_say}, {:ready, _}, %{sent_initial?: false} = data) do
    send_gemini(
      data,
      {:text,
       "[From the app] Say this, word for word, and nothing else: " <> inspect(data.initial_say)}
    )

    {:keep_state, %{data | sent_initial?: true}}
  end

  def handle_event({:timer, :initial_prompt}, {:ready, _}, %{sent_initial?: false} = data) do
    send_gemini(data, {:text, data.initial_prompt})
    {:keep_state, %{data | sent_initial?: true}}
  end

  def handle_event({:timer, :audio_end}, state, data) do
    case @audio_end_ms - (now() - data.last_audio_at) do
      left when left > 0 ->
        {:keep_state, data, [{:timer, :audio_end, left}]}

      _quiet ->
        if ready?(state), do: send_gemini(data, :audio_end)
        {:keep_state, %{data | audio_end_timer?: false}}
    end
  end

  # -- From the model, and tool results --

  def handle_event({:info, {:gemini_live_socket, event}}, state, data),
    do: event(event, state, data)

  def handle_event({:info, {:octoroom_agent_speaker, speaker}}, _state, data),
    do: {:keep_state, %{data | context: Map.put(data.context, :speaker, speaker)}}

  def handle_event({:info, {:octoroom_agent_active_speaker, participant_id}}, _state, data),
    do: {:keep_state, %{data | active_speaker_id: participant_id}}

  def handle_event({:info, {:octoroom_agent_frames, frames}}, _state, data),
    do: {:keep_state, %{data | context: Map.put(data.context, :frames, frames)}}

  def handle_event(
        {:info, {:octoroom_agent_async_tool_result, %{response: response} = result}},
        _state,
        data
      ) do
    if is_pid(data.owner) do
      send(data.owner, {:voice_pipeline, self(), {:tool_result, ToolResult.summary(result)}})
    end

    response =
      %{id: result.call_id, name: result.name, response: response}
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    send_gemini(data, {:tool_response, [response]})
    events = if result.event, do: [{:notify, {:control, result.event}}], else: []
    {:keep_state, data, events}
  end

  @impl true
  def terminate(_reason, _state, %{socket: socket}) when is_pid(socket),
    do: Process.exit(socket, :normal)

  def terminate(_reason, _state, _data), do: :ok

  # Saved by the agent, to resume the session if it restarts.
  defp event({:resumption, handle}, _state, data) do
    memory = %{gemini_handle: %{handle: handle, at: System.system_time(:millisecond)}}
    if is_pid(data.owner), do: send(data.owner, {:voice_pipeline, self(), {:memory, memory}})
    {:keep_state, data}
  end

  defp event(:resumption_failed, _state, data) do
    Logger.warning(
      "Gemini Live couldn't resume the session; starting a new one with the transcript"
    )

    {:keep_state, data}
  end

  defp event(:connected, _state, data), do: {:next_state, :connecting, data}

  defp event(:setup_complete, _state, data) do
    dur = if data.connect_started_at, do: max(now() - data.connect_started_at, 0)
    emit_session(data, :started, if(dur, do: %{duration_ms: dur}, else: %{}))
    data = %{data | connect_started_at: nil}
    {:next_state, {:ready, :idle}, data, initial_timer({:ready, :idle}, data)}
  end

  defp event({:audio, _pcm, _rate}, {:ready, :discarding}, _data), do: :keep_state_and_data

  defp event({:audio, pcm, sample_rate: rate}, _state, data) do
    ts = now()

    data =
      data
      |> ensure_response_started(ts)
      |> record_response_audio(pcm, rate, ts)
      |> Map.put(:hearing?, false)

    frame = %Frames.OutputAudio{audio: pcm, sample_rate: rate}
    {:next_state, {:ready, :generating}, data, [{:push, frame, :downstream}]}
  end

  defp event({:text, _text}, {:ready, :discarding}, _data), do: :keep_state_and_data

  defp event({:text, text}, _state, data) do
    data = data |> ensure_response_started(now())
    {:next_state, {:ready, :generating}, %{data | model_text: data.model_text <> text}}
  end

  # Someone started a turn: the agent stops if its reply is still playing.
  defp event({:transcription, :user, text, finished?}, state, data) do
    data = data |> ConversationEvents.append(:user, text) |> track_user_turn(text, now())

    {notify, data} =
      if String.trim(text) != "" and not data.hearing? and state != {:ready, :generating},
        do: {[{:notify, :user_speaking}], %{data | hearing?: true}},
        else: {[], data}

    data =
      if finished?,
        do: %{ConversationEvents.commit(data, :user) | hearing?: false},
        else: data

    {:keep_state, data, notify}
  end

  defp event({:transcription, :assistant, _text, _finished?}, {:ready, :discarding}, _data),
    do: :keep_state_and_data

  defp event({:transcription, :assistant, text, _finished?}, _state, data) do
    # The user's turn is over once the model answers.
    data = %{ConversationEvents.commit(data, :user) | hearing?: false}
    {:keep_state, ConversationEvents.append(data, :assistant, text)}
  end

  defp event({:tool_call, calls}, _state, data) do
    ToolExecutor.run_async(calls, data.tools, data.context, reply_to: data.reply_to)
    {:next_state, {:ready, :generating}, data}
  end

  # The model heard someone talk over it and stopped generating.
  defp event(:interrupted, {:ready, :discarding}, data),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}}

  defp event(:interrupted, _state, data) do
    data = data |> emit_response_stop(:interrupted) |> commit_assistant(:interrupted)

    {:next_state, {:ready, :self_interrupting}, data,
     [{:push, %Frames.Interruption{}, :downstream}]}
  end

  defp event(:turn_complete, {:ready, :discarding}, data),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}}

  defp event(:turn_complete, _state, data) do
    text = assistant_text(data)
    data = data |> emit_response_stop(:ok) |> commit_assistant(:completed)
    data = ConversationEvents.commit(data, :user)

    actions =
      if text == "",
        do: [],
        else: [{:push, %Frames.AssistantMessage{text: text}, :downstream}]

    {:next_state, {:ready, :idle}, data, actions}
  end

  defp event({:decode_error, reason}, _state, _data) do
    Logger.warning("Gemini Live decode error: #{inspect(reason)}")
    :keep_state_and_data
  end

  defp event({:disconnected, reason}, state, data) do
    Logger.warning("Gemini Live disconnected: #{inspect(reason)}; reconnecting")
    emit_session(data, :disconnected, %{}, %{reason: reason})
    data = ConversationEvents.commit(data, :user, :failed)

    data =
      if state == {:ready, :generating},
        do: data |> emit_response_stop(:error, reason) |> commit_assistant(:failed),
        else: %{data | response: nil}

    {:next_state, :connecting, %{data | connect_started_at: now(), hearing?: false},
     [{:notify, {:status, "Reconnecting"}}]}
  end

  defp event({:go_away, time_left}, _state, _data) do
    Logger.debug("Gemini Live closes this connection in #{inspect(time_left)}; will resume")
    :keep_state_and_data
  end

  defp event(_event, _state, _data), do: :keep_state_and_data

  defp ready?({:ready, _}), do: true
  defp ready?(_), do: false

  defp maybe_clear_discard({:ready, :discarding}, data, actions),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}, actions}

  defp maybe_clear_discard(_state, data, actions),
    do: {:keep_state, data, actions}

  # The transcript of the model's audio, or its text if it sent text instead.
  defp assistant_text(data) do
    case get_in(data, [:conversation_events, :pending, :assistant]) do
      text when is_binary(text) and text != "" -> text
      _ -> data.model_text
    end
  end

  defp commit_assistant(data, status) do
    text = assistant_text(data)

    data
    |> ConversationEvents.replace(:assistant, text)
    |> ConversationEvents.commit(:assistant, status)
    |> Map.put(:model_text, "")
  end

  defp initial_timer({:ready, _}, %{sent_initial?: false, started?: true} = s)
       when is_binary(s.initial_say) and s.initial_say != "",
       do: [{:timer, :initial_say, @initial_prompt_delay_ms}]

  defp initial_timer({:ready, _}, %{sent_initial?: false, started?: true} = s)
       when is_binary(s.initial_prompt) and s.initial_prompt != "",
       do: [{:timer, :initial_prompt, @initial_prompt_delay_ms}]

  defp initial_timer(_state, _data), do: []

  defp now, do: System.monotonic_time(:millisecond)

  # -- Telemetry --

  defp track_user_turn(data, text, ts) do
    if String.trim(text || "") == "" do
      data
    else
      user_turn =
        case data.user_turn do
          %{typed?: false} = ut ->
            %{ut | last_at: ts, text: ut.text <> text}

          _ ->
            %{started_at: ts, last_at: ts, text: text, speaker: nil, source: nil, typed?: false}
        end

      %{data | user_turn: user_turn}
    end
  end

  defp ensure_response_started(%{response: %{} = _} = data, _ts), do: data

  defp ensure_response_started(data, ts) do
    user = data.user_turn

    response = %{
      started_at: ts,
      first_audio_at: nil,
      audio_ms: 0,
      audio_chunks: 0,
      user_last_at: user && user.last_at,
      user_text: user && String.trim(user.text || ""),
      speaker: user && user.speaker,
      source: user && user.source,
      typed?: (user && user.typed?) || false
    }

    :telemetry.execute(
      [:octoroom_agent, :live, :response, :start],
      %{system_time: System.system_time(), monotonic_time: System.monotonic_time()},
      live_meta(data, %{speaker: response.speaker, typed: response.typed?})
    )

    %{data | response: response, user_turn: nil}
  end

  defp record_response_audio(data, <<>>, _rate, _ts), do: data

  defp record_response_audio(%{response: r} = data, pcm, rate, ts) do
    first_audio_at =
      if r.first_audio_at == nil do
        latency_ms = if r.user_last_at, do: max(ts - r.user_last_at, 0)

        measurements =
          %{system_time: System.system_time(), monotonic_time: System.monotonic_time()}
          |> then(fn m ->
            if latency_ms, do: Map.put(m, :response_latency_ms, latency_ms), else: m
          end)

        :telemetry.execute(
          [:octoroom_agent, :live, :response, :first_audio],
          measurements,
          live_meta(data, %{speaker: r.speaker, typed: r.typed?})
        )

        ts
      else
        r.first_audio_at
      end

    chunk_ms =
      if is_integer(rate) and rate > 0, do: div(byte_size(pcm) * 1_000, rate * 2), else: 0

    %{
      data
      | response: %{
          r
          | first_audio_at: first_audio_at,
            audio_ms: r.audio_ms + chunk_ms,
            audio_chunks: r.audio_chunks + 1
        }
    }
  end

  defp emit_response_stop(data, status, reason \\ nil)
  defp emit_response_stop(%{response: nil} = data, _status, _reason), do: data

  defp emit_response_stop(%{response: r} = data, status, reason) do
    ended_at = now()
    duration_ms = max(ended_at - r.started_at, 0)
    duration = System.convert_time_unit(duration_ms, :millisecond, :native)

    latency_ms =
      if r.user_last_at && r.first_audio_at, do: max(r.first_audio_at - r.user_last_at, 0)

    measurements =
      %{
        duration: duration,
        duration_ms: duration_ms,
        audio_ms: r.audio_ms,
        outputs: r.audio_chunks,
        ended_at_ms: ended_at
      }
      |> then(fn m ->
        if latency_ms, do: Map.put(m, :response_latency_ms, latency_ms), else: m
      end)

    extra =
      %{
        status: status,
        speaker: r.speaker,
        input: r.source,
        typed: r.typed?,
        user_text: if(r.user_text not in [nil, ""], do: r.user_text),
        assistant_text: assistant_text(data)
      }
      |> then(fn m -> if reason, do: Map.put(m, :reason, reason), else: m end)

    :telemetry.execute(
      [:octoroom_agent, :live, :response, :stop],
      measurements,
      live_meta(data, extra)
    )

    %{data | response: nil}
  end

  defp emit_session(data, event, measurements, extra \\ %{}) do
    :telemetry.execute(
      [:octoroom_agent, :live, :session],
      Map.merge(
        %{system_time: System.system_time(), monotonic_time: System.monotonic_time()},
        measurements
      ),
      live_meta(data, Map.put(extra, :event, event))
    )
  end

  defp live_meta(data, extra) do
    data.telemetry
    |> Map.merge(%{
      provider: :gemini,
      model: data.model,
      voice: data.voice,
      transport: :websocket
    })
    |> Map.merge(extra)
  end

  defp send_gemini(%{send: send}, message) when is_function(send, 1), do: send.(message)
  defp send_gemini(%{socket: nil}, _message), do: :ok

  defp send_gemini(%{socket: socket}, {:audio, audio}),
    do: WebSocket.send_audio(socket, audio, sample_rate: Protocol.send_sample_rate())

  defp send_gemini(%{socket: socket}, {:video, data, opts}),
    do: WebSocket.send_video(socket, data, opts)

  defp send_gemini(%{socket: socket}, :audio_end), do: WebSocket.send_audio_end(socket)
  defp send_gemini(%{socket: socket}, {:text, text}), do: WebSocket.send_text(socket, text)

  defp send_gemini(%{socket: socket}, {:tool_response, responses}),
    do: WebSocket.send_tool_response(socket, responses)

  # Picks one active video source so Gemini Live's single video stream never
  # flickers between participants: active screen share first, then the active
  # speaker's camera, then the most recently seen source.
  defp preferred_video_source(sources, _active_speaker_id) when map_size(sources) == 0, do: nil

  defp preferred_video_source(sources, active_speaker_id) do
    {source, _entry} =
      Enum.min_by(sources, fn {_src, entry} ->
        tier =
          cond do
            entry.track_source == "screen" -> 0
            active_speaker_id != nil and entry.participant_id == active_speaker_id -> 1
            true -> 2
          end

        {tier, -entry.at}
      end)

    source
  end

  defp video_track_source(source) when is_binary(source) do
    case String.split(source, "/", parts: 2) do
      [_id, kind] -> kind
      _ -> nil
    end
  end

  defp video_track_source(_), do: nil

  defp video_participant_id(source) when is_binary(source),
    do: source |> String.split("/") |> hd()

  defp video_participant_id(_), do: nil
end
