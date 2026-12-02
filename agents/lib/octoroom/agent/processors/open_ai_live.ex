defmodule Octoroom.Agent.Processors.OpenAILive do
  @moduledoc """
  OpenAI Live (`gpt-live-1.1` / `gpt-live-1`) full-duplex speech-to-speech as
  one stage: `InputAudio` in (resampled from 16 kHz to 24 kHz by default),
  `OutputAudio` out (24 kHz). The model listens and speaks simultaneously and
  takes its own turns.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:connecting`, `{:ready, :idle}`, `{:ready, :generating}`,
  `{:ready, :discarding}`, and `:paused`.

  Turns from the agent come in as text sent through `session.commentary.append`:
  a `Transcription` (typed by a participant, sent as `[speaker] text`), a
  `Prompt` (from the app), and `LLMText` (`Octoroom.Agent.say/3`, which asks
  the model to say the words verbatim).

  Because OpenAI Live is full-duplex and streams append-only audio and
  transcript deltas without per-turn completion markers, this stage commits
  user and assistant turns after brief idle pauses (`:user_idle` and
  `:assistant_idle`), pushing an `AssistantMessage` when an utterance settles
  so presence returns to `"listening"`. When it hears someone start speaking
  while an earlier reply's audio may still be playing, it notifies
  `:user_speaking` so the agent interrupts playback.

  Tools run through OpenAI Live's Responses delegation (`delegation: [model: ...]`).
  Any `%Octoroom.Agent.Tool{}` structs from the agent are declared alongside
  hosted tools in `delegation.responses.tools`; incoming `function_call` items
  run asynchronously via `Octoroom.Agent.ToolExecutor`, returning
  `response.item.create` (`function_call_output`) and a single `response.create`
  once a batch finishes. With `delegation: :client`, `session.delegation.created`
  events are notified as `{:delegation, delegation}`.

  Conversation items go to the owner (`Octoroom.Agent.ConversationEvents`):
  the model's input and output transcripts. User items have no `speaker`
  unless typed.

  Options: `:model` (needed, such as `"gpt-live-1.1"`), `:voice` (default
  `"marin"`), `:api_key` (default `OPENAI_API_KEY`), `:transport` (`:webrtc`,
  the default, or `:websocket`), `:sample_rate` (`24_000` default, or `16_000`;
  WebSocket only), `:delegation` (`:client`, `[model: "...", ...]`, or a
  delegation map), `:idle_timeout_s` (`5..60` seconds before standby, or `nil`
  to omit; WebRTC only), `:wake_policy` (`:speech`, `[type: :speech,
  vad_threshold: 0.5]`, or a map; WebRTC only), `:initial_items`, and,
  defaulting to the runner context's, `:instructions`, `:initial_prompt`,
  `:initial_say`,
  `:tools` and `:context`. The transport starts only under a runner; for tests,
  pass `send: fn message -> ... end` to capture what would go to OpenAI, and
  feed its events with `{:openai_live_socket, event}`.
  """

  use Octoroom.Agent.Processor.StateMachine

  require Logger

  alias Octoroom.Agent.Audio.PCM16
  alias Octoroom.Agent.ConversationEvents
  alias Octoroom.Agent.OpenAILive.{Protocol, WebRTC, WebSocket}
  alias Octoroom.Agent.Restore
  alias Octoroom.Agent.ToolExecutor
  alias Octoroom.Agent.ToolResult

  @output_sample_rate 24_000
  @initial_prompt_delay_ms 1_000
  # Quiet gap with no input audio before telling OpenAI Live to feed silence.
  @audio_end_ms 200
  # Idle gaps used to finalize full-duplex transcript/audio bursts.
  @assistant_idle_ms 600
  @user_idle_ms 800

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
    transport = Protocol.transport(Keyword.get(opts, :transport, Protocol.default_transport()))

    sample_rate =
      Protocol.sample_rate(Keyword.get(opts, :sample_rate, Protocol.default_sample_rate()))

    delegation = Keyword.get(opts, :delegation)

    if delegation != nil do
      Protocol.delegation(delegation, tools)
    end

    idle_timeout_s =
      if Keyword.has_key?(opts, :idle_timeout_s),
        do: Protocol.idle_timeout_s(opts[:idle_timeout_s])

    wake_policy =
      if Keyword.has_key?(opts, :wake_policy),
        do: Protocol.wake_policy(opts[:wake_policy])

    if transport == :websocket and (idle_timeout_s != nil or wake_policy != nil) do
      raise ArgumentError, "idle_timeout_s and wake_policy require transport: :webrtc"
    end

    if tools != [] and delegation in [nil, false] do
      Logger.warning(
        "OpenAI Live has #{length(tools)} tool(s) but no :delegation configured; " <>
          "pass delegation: [model: \"...\"] to enable tool calls"
      )
    end

    voice = Keyword.get(opts, :voice, Protocol.default_voice())

    setup =
      [
        model: model,
        voice: voice,
        sample_rate: sample_rate,
        instructions:
          Restore.with_transcript(
            instructions,
            resume[:items],
            resume[:tool_results],
            restore,
            resume != %{}
          ),
        delegation: delegation,
        tools: tools
      ] ++ Keyword.take(opts, [:initial_items, :idle_timeout_s, :wake_policy])

    data = %{
      send: Keyword.get(opts, :send),
      transport: transport,
      model: model,
      voice: voice,
      telemetry: Map.get(ctx, :telemetry, %{}),
      connect_started_at: now(),
      user_turn: nil,
      response: nil,
      socket: nil,
      reply_to: Map.get(ctx, :runner) || self(),
      tools: tools,
      context: Keyword.get(opts, :context, Map.get(ctx, :context, %{})) || %{},
      initial_prompt: Keyword.get(opts, :initial_prompt, Map.get(ctx, :initial_prompt)),
      initial_say: Keyword.get(opts, :initial_say, Map.get(ctx, :initial_say)),
      sample_rate: sample_rate,
      in_resample: nil,
      out_resample: nil,
      started?: false,
      sent_initial?: false,
      input_muted?: false,
      hearing?: false,
      last_audio_at: nil,
      audio_end_timer?: false,
      last_output_at: nil,
      assistant_idle_timer?: false,
      last_user_transcript_at: nil,
      user_idle_timer?: false,
      pending_tool_calls: MapSet.new(),
      owner: Map.get(ctx, :owner),
      conversation_events: ConversationEvents.new()
    }

    case ctx do
      %{runner: runner} when is_pid(runner) and is_nil(data.send) ->
        transport_mod = transport_module(transport)

        with {:ok, api_key} <- api_key(opts),
             {:ok, socket} <-
               transport_mod.start_link(
                 api_key: api_key,
                 parent: runner,
                 setup: setup
               ) do
          {:ok, :connecting, %{data | socket: socket}}
        end

      _test ->
        send_openai(data, {:connect, [transport: transport, setup: setup]})
        {:ok, :connecting, data}
    end
  end

  defp transport_module(:webrtc), do: WebRTC
  defp transport_module(:websocket), do: WebSocket

  defp api_key(opts) do
    key = Keyword.get(opts, :api_key) || System.get_env("OPENAI_API_KEY")

    if is_binary(key) and key != "",
      do: {:ok, key},
      else: {:error, {:missing_env, "OPENAI_API_KEY"}}
  end

  @impl true
  def state_enter(_old, :connecting, data) do
    {:keep_state,
     %{
       data
       | input_muted?: false,
         hearing?: false,
         audio_end_timer?: false,
         assistant_idle_timer?: false,
         user_idle_timer?: false,
         in_resample: nil,
         out_resample: nil,
         pending_tool_calls: MapSet.new()
     },
     [
       {:cancel_timer, :initial_say},
       {:cancel_timer, :initial_prompt},
       {:cancel_timer, :audio_end},
       {:cancel_timer, :assistant_idle},
       {:cancel_timer, :user_idle}
     ]}
  end

  def state_enter(_old, :paused, data) do
    {:keep_state,
     %{
       data
       | hearing?: false,
         assistant_idle_timer?: false,
         user_idle_timer?: false
     }, [{:cancel_timer, :assistant_idle}, {:cancel_timer, :user_idle}]}
  end

  def state_enter(_old, _new, _data), do: :keep_state_and_data

  # -- Frames from the agent --

  @impl true
  def handle_event(
        %Frames.InputAudio{audio: audio, sample_rate: rate},
        state,
        %{transport: :webrtc} = data
      ) do
    # WebRTC paces Opus RTP (with silence when idle) directly; audio can flow
    # as soon as the peer is up, including to wake a speech-policy session.
    if ready?(state) or state == :paused or data.socket != nil do
      send_openai(data, {:audio, audio, sample_rate: rate})
    end

    {:keep_state, %{data | last_audio_at: now()}}
  end

  def handle_event(%Frames.InputAudio{audio: audio, sample_rate: rate}, state, data) do
    data =
      if ready?(state) do
        data =
          if data.input_muted? do
            send_openai(data, :unmute)
            %{data | input_muted?: false}
          else
            data
          end

        {pcm, resample} = PCM16.resample_stream(audio, rate, data.sample_rate, data.in_resample)
        if pcm != <<>>, do: send_openai(data, {:audio, pcm})
        %{data | in_resample: resample}
      else
        data
      end

    data = %{data | last_audio_at: now()}

    if data.audio_end_timer?,
      do: {:keep_state, data},
      else: {:keep_state, %{data | audio_end_timer?: true}, [{:timer, :audio_end, @audio_end_ms}]}
  end

  def handle_event(%Frames.Start{} = frame, state, data) do
    data = %{data | started?: true}
    {:keep_state, data, [{:push, frame, :downstream} | initial_timer(state, data)]}
  end

  def handle_event(%Frames.Interruption{} = frame, {:ready, :generating}, data) do
    data =
      data
      |> emit_response_stop(:interrupted)
      |> commit_assistant(:interrupted)
      |> Map.put(:last_output_at, now())

    {timers, data} = ensure_assistant_idle_timer(data)
    {:next_state, {:ready, :discarding}, data, [{:push, frame, :downstream} | timers]}
  end

  def handle_event(%Frames.Interruption{} = frame, _state, data),
    do: {:keep_state, data, [{:push, frame, :downstream}]}

  # A typed turn: who said it, for the model and for tools.
  def handle_event(%Frames.Transcription{text: text} = frame, state, data)
      when is_binary(text) do
    message = if frame.speaker, do: "[#{frame.speaker}] #{text}", else: text
    send_openai(data, {:commentary, message})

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
    send_openai(data, {:commentary, "[From the app, not said by anyone on the call] " <> text})
    maybe_clear_discard(state, data, [{:notify, {:status, "Thinking"}}])
  end

  def handle_event(%Frames.LLMText{text: text}, state, data) do
    send_openai(
      data,
      {:commentary, "[From the app] Say this, word for word, and nothing else: " <> inspect(text)}
    )

    maybe_clear_discard(state, data, [])
  end

  def handle_event(%module{}, _state, _data)
      when module in [
             Frames.LLMResponseStart,
             Frames.LLMResponseEnd,
             Frames.InputImage,
             Frames.VideoInactive
           ],
      do: :keep_state_and_data

  # -- Timers --

  def handle_event({:timer, :initial_say}, {:ready, _}, %{sent_initial?: false} = data) do
    send_openai(
      data,
      {:commentary,
       "[From the app] Say this, word for word, and nothing else: " <> inspect(data.initial_say)}
    )

    {:keep_state, %{data | sent_initial?: true}}
  end

  def handle_event({:timer, :initial_prompt}, {:ready, _}, %{sent_initial?: false} = data) do
    send_openai(data, {:commentary, data.initial_prompt})
    {:keep_state, %{data | sent_initial?: true}}
  end

  def handle_event({:timer, :audio_end}, state, data) do
    case @audio_end_ms - (now() - data.last_audio_at) do
      left when left > 0 ->
        {:keep_state, data, [{:timer, :audio_end, left}]}

      _quiet ->
        data =
          if ready?(state) and not data.input_muted? do
            send_openai(data, :mute)
            %{data | input_muted?: true}
          else
            data
          end

        {:keep_state, %{data | audio_end_timer?: false}}
    end
  end

  def handle_event({:timer, :assistant_idle}, _state, %{last_output_at: nil} = data),
    do: {:keep_state, %{data | assistant_idle_timer?: false}}

  def handle_event({:timer, :assistant_idle}, state, data) do
    case @assistant_idle_ms - (now() - data.last_output_at) do
      left when left > 0 ->
        {:keep_state, data, [{:timer, :assistant_idle, left}]}

      _idle ->
        finish_assistant_turn(state, %{data | assistant_idle_timer?: false})
    end
  end

  def handle_event({:timer, :user_idle}, _state, %{last_user_transcript_at: nil} = data),
    do: {:keep_state, %{data | user_idle_timer?: false}}

  def handle_event({:timer, :user_idle}, _state, data) do
    case @user_idle_ms - (now() - data.last_user_transcript_at) do
      left when left > 0 ->
        {:keep_state, data, [{:timer, :user_idle, left}]}

      _idle ->
        data =
          data
          |> ConversationEvents.commit(:user, :completed)
          |> Map.merge(%{hearing?: false, user_idle_timer?: false})

        {:keep_state, data}
    end
  end

  # -- From the model, and tool results --

  def handle_event({:info, {:openai_live_socket, event}}, state, data),
    do: event(event, state, data)

  def handle_event({:info, {:octoroom_agent_speaker, speaker}}, _state, data),
    do: {:keep_state, %{data | context: Map.put(data.context, :speaker, speaker)}}

  def handle_event({:info, {:octoroom_agent_frames, frames}}, _state, data),
    do: {:keep_state, %{data | context: Map.put(data.context, :frames, frames)}}

  def handle_event(
        {:info, {:octoroom_agent_async_tool_result, %{response: response} = result}},
        state,
        data
      ) do
    if is_pid(data.owner) do
      send(data.owner, {:voice_pipeline, self(), {:tool_result, ToolResult.summary(result)}})
    end

    events = if result.event, do: [{:notify, {:control, result.event}}], else: []

    if ready?(state) and MapSet.member?(data.pending_tool_calls, result.call_id) do
      send_openai(data, {:tool_output, result.call_id, response})
      pending = MapSet.delete(data.pending_tool_calls, result.call_id)
      if MapSet.size(pending) == 0, do: send_openai(data, :response_create)
      {:keep_state, %{data | pending_tool_calls: pending}, events}
    else
      {:keep_state, data, events}
    end
  end

  def handle_event({:info, {:openai_live, kind, content, opts}}, _state, data)
      when kind in [:commentary, :thinking, :instructions] and is_binary(content) and
             is_list(opts) do
    send_openai(data, {kind, content, opts})
    {:keep_state, data}
  end

  @impl true
  def terminate(_reason, _state, %{socket: socket, transport: transport}) when is_pid(socket) do
    transport_module(transport).close(socket)
    :ok
  end

  def terminate(_reason, _state, _data), do: :ok

  # -- Socket events --

  defp event(:connected, _state, data), do: {:next_state, :connecting, data}

  defp event({:session_started, _session}, _state, data) do
    dur = if data.connect_started_at, do: max(now() - data.connect_started_at, 0)
    emit_session(data, :started, if(dur, do: %{duration_ms: dur}, else: %{}))
    data = %{data | connect_started_at: nil}
    {:next_state, {:ready, :idle}, data, initial_timer({:ready, :idle}, data)}
  end

  defp event({:audio, _pcm, _rate}, {:ready, :discarding}, data) do
    data = %{data | last_output_at: now()}
    {timers, data} = ensure_assistant_idle_timer(data)
    {:keep_state, data, timers}
  end

  defp event({:audio, pcm, sample_rate: rate}, _state, data) do
    {out_pcm, resample} =
      PCM16.resample_stream(pcm, rate, @output_sample_rate, data.out_resample)

    ts = now()

    data =
      data
      |> ConversationEvents.commit(:user, :completed)
      |> ensure_response_started(ts)
      |> record_response_audio(out_pcm, ts)
      |> Map.merge(%{
        hearing?: false,
        out_resample: resample,
        last_output_at: ts
      })

    {timers, data} = ensure_assistant_idle_timer(data)

    actions =
      if out_pcm == <<>> do
        timers
      else
        frame = %Frames.OutputAudio{audio: out_pcm, sample_rate: @output_sample_rate}
        [{:push, frame, :downstream} | timers]
      end

    {:next_state, {:ready, :generating}, data, actions}
  end

  defp event({:transcription, :user, text}, state, data) do
    ts = now()
    data = data |> ConversationEvents.append(:user, text) |> track_user_turn(text, ts)

    {notify, data} =
      if String.trim(text) != "" and not data.hearing? and state != {:ready, :generating},
        do: {[{:notify, :user_speaking}], %{data | hearing?: true}},
        else: {[], data}

    {timers, data} = ensure_user_idle_timer(%{data | last_user_transcript_at: ts})
    {:keep_state, data, notify ++ timers}
  end

  defp event({:transcription, :assistant, _text}, {:ready, :discarding}, data) do
    data = %{data | last_output_at: now()}
    {timers, data} = ensure_assistant_idle_timer(data)
    {:keep_state, data, timers}
  end

  defp event({:transcription, :assistant, text}, _state, data) do
    ts = now()

    data =
      data
      |> ConversationEvents.commit(:user, :completed)
      |> ConversationEvents.append(:assistant, text)
      |> ensure_response_started(ts)
      |> Map.merge(%{hearing?: false, last_output_at: ts})

    {timers, data} = ensure_assistant_idle_timer(data)
    {:next_state, {:ready, :generating}, data, timers}
  end

  defp event({:tool_call, calls}, _state, data) do
    ids = for call <- calls, is_binary(call[:id]), do: call.id
    pending = Enum.reduce(ids, data.pending_tool_calls, &MapSet.put(&2, &1))
    ToolExecutor.run_async(calls, data.tools, data.context, reply_to: data.reply_to)
    {:next_state, {:ready, :generating}, %{data | pending_tool_calls: pending}}
  end

  defp event({:delegation_created, delegation}, _state, _data),
    do: {:keep_state_and_data, [{:notify, {:delegation, delegation}}]}

  defp event({:session_paused, _frame}, state, data) do
    Logger.debug("OpenAI Live session paused (standby)")
    emit_session(data, :paused)
    data = ConversationEvents.commit(data, :user, :completed)

    data =
      if state == {:ready, :generating},
        do: data |> emit_response_stop(:ok) |> commit_assistant(:completed),
        else: %{data | response: nil}

    {:next_state, :paused, data, [{:notify, :session_paused}]}
  end

  defp event({:session_resumed, _frame}, _state, data) do
    Logger.debug("OpenAI Live session resumed")
    emit_session(data, :resumed)
    {:next_state, {:ready, :idle}, data, [{:notify, :session_resumed}]}
  end

  defp event({:error, error}, _state, data) do
    Logger.warning("OpenAI Live error: #{inspect(error)}")
    emit_session(data, :error, %{}, %{reason: error})
    frame = %Frames.Error{processor: __MODULE__, reason: error, fatal?: false}
    {:keep_state, data, [{:push, frame, :upstream}]}
  end

  defp event({:session_closed, reason, _frame}, state, data) do
    Logger.info("OpenAI Live session closed: #{inspect(reason)}")
    emit_session(data, :closed, %{}, %{reason: reason})
    data = ConversationEvents.commit(data, :user, :completed)

    data =
      if state == {:ready, :generating},
        do: data |> emit_response_stop(:ok) |> commit_assistant(:completed),
        else: %{data | response: nil}

    {:next_state, :connecting, data}
  end

  defp event({:decode_error, reason}, _state, _data) do
    Logger.warning("OpenAI Live decode error: #{inspect(reason)}")
    :keep_state_and_data
  end

  defp event({:disconnected, reason}, state, data) do
    Logger.warning("OpenAI Live disconnected: #{inspect(reason)}; reconnecting")
    emit_session(data, :disconnected, %{}, %{reason: reason})
    data = ConversationEvents.commit(data, :user, :failed)

    data =
      if state == {:ready, :generating},
        do: data |> emit_response_stop(:error, reason) |> commit_assistant(:failed),
        else: %{data | response: nil}

    {:next_state, :connecting, %{data | connect_started_at: now()},
     [{:notify, {:status, "Reconnecting"}}]}
  end

  defp event(_event, _state, _data), do: :keep_state_and_data

  defp finish_assistant_turn({:ready, :discarding}, data),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}}

  defp finish_assistant_turn({:ready, :generating}, data) do
    text = assistant_text(data)
    data = data |> emit_response_stop(:ok) |> commit_assistant(:completed)

    {:next_state, {:ready, :idle}, data,
     [{:push, %Frames.AssistantMessage{text: text}, :downstream}]}
  end

  defp finish_assistant_turn(_state, data), do: {:keep_state, data}

  defp ready?({:ready, _}), do: true
  defp ready?(_), do: false

  defp maybe_clear_discard({:ready, :discarding}, data, actions),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}, actions}

  defp maybe_clear_discard(_state, data, actions),
    do: {:keep_state, data, actions}

  defp ensure_assistant_idle_timer(%{assistant_idle_timer?: true} = data), do: {[], data}

  defp ensure_assistant_idle_timer(data),
    do: {[{:timer, :assistant_idle, @assistant_idle_ms}], %{data | assistant_idle_timer?: true}}

  defp ensure_user_idle_timer(%{user_idle_timer?: true} = data), do: {[], data}

  defp ensure_user_idle_timer(data),
    do: {[{:timer, :user_idle, @user_idle_ms}], %{data | user_idle_timer?: true}}

  defp assistant_text(data) do
    case get_in(data, [:conversation_events, :pending, :assistant]) do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp commit_assistant(data, status) do
    ConversationEvents.commit(data, :assistant, status)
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
      audio_bytes: 0,
      audio_chunks: 0,
      user_started_at: user && user.started_at,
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

  defp record_response_audio(data, <<>>, _ts), do: data

  defp record_response_audio(%{response: r} = data, pcm, ts) do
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

    %{
      data
      | response: %{
          r
          | first_audio_at: first_audio_at,
            audio_bytes: r.audio_bytes + byte_size(pcm),
            audio_chunks: r.audio_chunks + 1
        }
    }
  end

  defp emit_response_stop(data, status, reason \\ nil)
  defp emit_response_stop(%{response: nil} = data, _status, _reason), do: data

  defp emit_response_stop(%{response: r} = data, status, reason) do
    ended_at = data.last_output_at || now()
    duration_ms = max(ended_at - r.started_at, 0)
    duration = System.convert_time_unit(duration_ms, :millisecond, :native)

    latency_ms =
      if r.user_last_at && r.first_audio_at, do: max(r.first_audio_at - r.user_last_at, 0)

    # 24 kHz mono s16le = 48 bytes per ms
    audio_ms = div(r.audio_bytes, 48)

    measurements =
      %{
        duration: duration,
        duration_ms: duration_ms,
        audio_ms: audio_ms,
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

  defp emit_session(data, event, measurements \\ %{}, extra \\ %{}) do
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
      provider: :openai,
      model: data.model,
      voice: data.voice,
      transport: data.transport
    })
    |> Map.merge(extra)
  end

  defp send_openai(%{send: send}, message) when is_function(send, 1), do: send.(message)
  defp send_openai(%{socket: nil}, _message), do: :ok

  defp send_openai(%{socket: socket, transport: :webrtc}, {:audio, audio, opts}),
    do: WebRTC.send_audio(socket, audio, opts)

  defp send_openai(%{socket: socket, transport: transport}, {:audio, audio}),
    do: transport_module(transport).send_audio(socket, audio)

  defp send_openai(%{socket: socket, transport: transport}, :mute),
    do: transport_module(transport).send_mute(socket)

  defp send_openai(%{socket: socket, transport: transport}, :unmute),
    do: transport_module(transport).send_unmute(socket)

  defp send_openai(%{socket: socket, transport: transport}, {:commentary, text}),
    do: transport_module(transport).send_commentary(socket, text)

  defp send_openai(%{socket: socket, transport: transport}, {:commentary, text, opts}),
    do: transport_module(transport).send_commentary(socket, text, opts)

  defp send_openai(%{socket: socket, transport: transport}, {:thinking, text, opts}),
    do: transport_module(transport).send_thinking(socket, text, opts)

  defp send_openai(%{socket: socket, transport: transport}, {:instructions, text, opts}),
    do: transport_module(transport).send_instructions(socket, text, opts)

  defp send_openai(%{socket: socket, transport: transport}, {:tool_output, call_id, output}),
    do: transport_module(transport).send_tool_output(socket, call_id, output)

  defp send_openai(%{socket: socket, transport: transport}, :response_create),
    do: transport_module(transport).send_response_create(socket)
end
