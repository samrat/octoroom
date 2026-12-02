defmodule Octoroom.Agent.Processors.NuanceLive do
  @moduledoc """
  Nuance Live real-time audiovisual AI persona as one stage: `InputAudio` in,
  `OutputAudio` (24 kHz mono PCM16) and `OutputVideo` (encoded WebRTC RTP) out.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:connecting`, `{:ready, :idle}`, `{:ready, :generating}`, and
  `{:ready, :discarding}`.

  The persona speaks and animates in full duplex inside a Nuance LiveKit room;
  this processor bridges audio, video RTP, keyframe (PLI) requests, transcripts,
  typed messages, and function tools (`delegation: [model: "default", ...]`)
  with Octoroom's room pipeline.

  Options:
    * `:persona` - `"sam"` (default), `"sonia"`, or `"mira"`
    * `:api_key` - Nuance API key (`nk_...`), default `NUANCE_API_KEY`
    * `:expressiveness` - optional number in `0..2` (default `1`)
    * `:delegation` - `:none`, `:client`, `[model: "default", ...]`, or raw map
      (defaults to `responses` delegation with `model: "default"` when the agent
      defines tools, or `:none` otherwise)
    * `:runtime_tools` - `[stay_quiet: true, end_call: false, call_time: false]`
    * `:timezone` - optional IANA timezone string (e.g. `"Europe/London"`)
    * `:max_session_seconds` - optional max duration in seconds
    * `:green_screen` - boolean (default `false`)
    * `:end_user_id` - optional end-user identifier for Nuance safety isolation
    * `:base_url` - API base URL (default `"https://api.nuancelabs.ai"`)
  """

  use Octoroom.Agent.Processor.StateMachine

  require Logger

  alias Octoroom.Agent.Audio.PCM16
  alias Octoroom.Agent.ConversationEvents
  alias Octoroom.Agent.NuanceLive.{Protocol, Session}
  alias Octoroom.Agent.Restore
  alias Octoroom.Agent.ToolExecutor
  alias Octoroom.Agent.ToolResult

  @output_sample_rate 24_000
  @user_idle_ms 800

  @impl true
  def init(opts, ctx) do
    persona = Protocol.persona(Keyword.get(opts, :persona))
    expressiveness = Protocol.expressiveness(Keyword.get(opts, :expressiveness))
    tools = Keyword.get(opts, :tools, Map.get(ctx, :tools, []))
    instructions = Keyword.get(opts, :instructions, Map.get(ctx, :instructions))
    restore = Restore.normalize(Keyword.get(opts, :restore, Map.get(ctx, :restore, true)))
    resume = if restore.enabled?, do: Map.get(ctx, :resume) || %{}, else: %{}

    delegation = Protocol.delegation(Keyword.get(opts, :delegation), tools)
    runtime_tools = Protocol.runtime_tools(Keyword.get(opts, :runtime_tools))

    end_user_id =
      Keyword.get(opts, :end_user_id) ||
        case Map.get(ctx, :session_id) do
          id when is_binary(id) -> "octoroom:#{id}"
          _ -> nil
        end

    setup =
      [
        persona: persona,
        expressiveness: expressiveness,
        instructions:
          Restore.with_transcript(
            instructions,
            resume[:items],
            resume[:tool_results],
            restore,
            resume != %{}
          ),
        delegation: delegation,
        tools: tools,
        runtime_tools: runtime_tools,
        end_user_id: end_user_id
      ] ++
        Keyword.take(opts, [
          :timezone,
          :max_session_seconds,
          :green_screen,
          :camera,
          :camera_input
        ])

    responses_delegation? =
      match?(%{type: "responses"}, delegation) or match?(%{"type" => "responses"}, delegation)

    data = %{
      send: Keyword.get(opts, :send),
      persona: persona,
      responses_delegation?: responses_delegation?,
      telemetry: Map.get(ctx, :telemetry, %{}),
      connect_started_at: now(),
      user_turn: nil,
      response: nil,
      session: nil,
      reply_to: Map.get(ctx, :runner) || self(),
      tools: tools,
      context: Keyword.get(opts, :context, Map.get(ctx, :context, %{})) || %{},
      initial_prompt: Keyword.get(opts, :initial_prompt, Map.get(ctx, :initial_prompt)),
      initial_say: Keyword.get(opts, :initial_say, Map.get(ctx, :initial_say)),
      out_resample: nil,
      started?: false,
      sent_initial?: false,
      hearing?: false,
      last_user_transcript_at: nil,
      user_idle_timer?: false,
      # Tool call batching: wait for BOTH step `response.completed` AND all tool calls finished.
      pending_tool_calls: MapSet.new(),
      completed_tool_outputs: [],
      step_completed?: false,
      owner: Map.get(ctx, :owner),
      last_video_input: nil,
      conversation_events: ConversationEvents.new()
    }

    case ctx do
      %{runner: runner} when is_pid(runner) and is_nil(data.send) ->
        with {:ok, api_key} <- api_key(opts),
             {:ok, session} <-
               Session.start_link(
                 [api_key: api_key, parent: runner, setup: setup] ++
                   Keyword.take(opts, [:base_url, :webrtc_opts])
               ) do
          {:ok, :connecting, %{data | session: session}}
        end

      _test ->
        send_nuance(data, {:connect, [setup: setup]})
        {:ok, :connecting, data}
    end
  end

  defp api_key(opts) do
    key = Keyword.get(opts, :api_key) || System.get_env("NUANCE_API_KEY")

    if is_binary(key) and key != "",
      do: {:ok, key},
      else: {:error, {:missing_env, "NUANCE_API_KEY"}}
  end

  @impl true
  def state_enter(_old, :connecting, data) do
    {:keep_state,
     %{
       data
       | hearing?: false,
         user_idle_timer?: false,
         pending_tool_calls: MapSet.new(),
         completed_tool_outputs: [],
         step_completed?: false
     }, [{:cancel_timer, :user_idle}]}
  end

  def state_enter(_old, _new, _data), do: :keep_state_and_data

  # -- Frames from the agent --

  @impl true
  def handle_event(%Frames.InputAudio{audio: audio, sample_rate: rate}, state, data) do
    if ready?(state) or data.session != nil do
      send_nuance(data, {:audio, audio, sample_rate: rate})
    end

    {:keep_state, data}
  end

  def handle_event(
        %Frames.InputVideo{packet: %ExRTP.Packet{} = packet, source: source, codec: codec},
        state,
        data
      ) do
    if ready?(state) or data.session != nil do
      send_nuance(data, {:video, packet, codec})
    end

    {:keep_state, %{data | last_video_input: source || data.last_video_input}}
  end

  def handle_event(%Frames.Start{} = frame, state, data) do
    data = %{data | started?: true}
    {:keep_state, maybe_send_initial(state, data), [{:push, frame, :downstream}]}
  end

  def handle_event(%Frames.Interruption{} = frame, {:ready, :generating}, data) do
    send_nuance(data, {:json, Protocol.interrupt_frame()})
    data = data |> emit_response_stop(:interrupted) |> commit_assistant(:interrupted)
    {:next_state, {:ready, :discarding}, data, [{:push, frame, :downstream}]}
  end

  def handle_event(%Frames.Interruption{} = frame, _state, data),
    do: {:keep_state, data, [{:push, frame, :downstream}]}

  def handle_event(%Frames.Transcription{text: text} = frame, state, data)
      when is_binary(text) do
    message = if frame.speaker, do: "[#{frame.speaker}] #{text}", else: text

    if data.responses_delegation? do
      send_nuance(data, {:json, Protocol.user_message_item_frame(message)})
      send_nuance(data, {:json, Protocol.response_create_frame()})
    else
      send_nuance(data, {:json, Protocol.commentary_append_frame(message)})
      send_nuance(data, {:json, Protocol.response_create_frame()})
    end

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
    send_nuance(data, {:json, Protocol.instructions_append_frame(text)})
    send_nuance(data, {:json, Protocol.response_create_frame()})
    maybe_clear_discard(state, data, [{:notify, {:status, "Thinking"}}])
  end

  def handle_event(%Frames.LLMText{text: text}, state, data) do
    send_nuance(
      data,
      {:json, Protocol.commentary_append_frame("Say this to the user right now: " <> text)}
    )

    send_nuance(data, {:json, Protocol.response_create_frame()})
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

  def handle_event({:timer, :user_idle}, _state, %{last_user_transcript_at: nil} = data),
    do: {:keep_state, %{data | user_idle_timer?: false}}

  def handle_event({:timer, :user_idle}, _state, data) do
    case @user_idle_ms - (now() - data.last_user_transcript_at) do
      left when left > 0 ->
        {:keep_state, data, [{:timer, :user_idle, left}]}

      _idle ->
        {:keep_state, %{data | hearing?: false, user_idle_timer?: false}}
    end
  end

  # -- From Nuance Live session, PLI requests, and tool results --

  def handle_event({:info, {:nuance_live_socket, event}}, state, data),
    do: event(event, state, data)

  def handle_event({:info, :octoroom_video_pli}, _state, data) do
    send_nuance(data, :request_keyframe)
    {:keep_state, data}
  end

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
      pending = MapSet.delete(data.pending_tool_calls, result.call_id)
      outputs = [{result.call_id, response} | data.completed_tool_outputs]

      data = %{data | pending_tool_calls: pending, completed_tool_outputs: outputs}
      data = maybe_flush_tool_results(data)
      {:keep_state, data, events}
    else
      {:keep_state, data, events}
    end
  end

  @impl true
  def terminate(_reason, _state, %{session: session}) when is_pid(session) do
    Session.close(session)
    :ok
  end

  def terminate(_reason, _state, _data), do: :ok

  # -- Nuance Live events --

  defp event(:connected, _state, _data), do: :keep_state_and_data

  defp event(:camera_pli, _state, %{last_video_input: input} = data) when is_binary(input),
    do: {:keep_state, data, [{:notify, {:request_pli, input}}]}

  defp event(:camera_pli, _state, _data), do: :keep_state_and_data

  defp event({:status, status}, _state, _data),
    do: {:keep_state_and_data, [{:notify, {:status, status}}]}

  defp event({:session_started, _session}, _state, data) do
    dur = if data.connect_started_at, do: max(now() - data.connect_started_at, 0)
    emit_session(data, :started, if(dur, do: %{duration_ms: dur}, else: %{}))
    data = %{data | connect_started_at: nil}
    {:next_state, {:ready, :idle}, maybe_send_initial({:ready, :idle}, data)}
  end

  defp event({:video_rtp, %ExRTP.Packet{} = packet, codec}, _state, _data),
    do:
      {:keep_state_and_data,
       [{:push, %Frames.OutputVideo{packet: packet, codec: codec}, :downstream}]}

  defp event({:video_rtp, %ExRTP.Packet{} = packet}, _state, _data),
    do: {:keep_state_and_data, [{:push, %Frames.OutputVideo{packet: packet}, :downstream}]}

  defp event({:audio, _pcm, _rate}, {:ready, :discarding}, _data), do: :keep_state_and_data

  defp event({:audio, pcm, sample_rate: rate}, _state, data) do
    {out_pcm, resample} =
      PCM16.resample_stream(pcm, rate, @output_sample_rate, data.out_resample)

    ts = now()

    data =
      data
      |> ensure_response_started(ts)
      |> record_response_audio(out_pcm, ts)
      |> Map.merge(%{hearing?: false, out_resample: resample})

    actions =
      if out_pcm == <<>>,
        do: [],
        else: [
          {:push, %Frames.OutputAudio{audio: out_pcm, sample_rate: @output_sample_rate},
           :downstream}
        ]

    {:next_state, {:ready, :generating}, data, actions}
  end

  defp event({:transcription_delta, :user, text}, state, data) do
    ts = now()
    data = data |> ConversationEvents.append(:user, text) |> track_user_turn(text, ts)

    {notify, data} =
      if String.trim(text) != "" and not data.hearing? and state != {:ready, :generating},
        do: {[{:notify, :user_speaking}], %{data | hearing?: true}},
        else: {[], data}

    {timers, data} = ensure_user_idle_timer(%{data | last_user_transcript_at: ts})
    {:keep_state, data, notify ++ timers}
  end

  defp event({:transcription_done, :user, text, _meta}, _state, data) do
    data =
      data
      |> ConversationEvents.replace(:user, text)
      |> ConversationEvents.commit(:user, :completed)
      |> Map.put(:hearing?, false)

    {:keep_state, data}
  end

  defp event({:transcription, :assistant, _text}, {:ready, :discarding}, _data),
    do: :keep_state_and_data

  defp event({:transcription, :assistant, text}, _state, data) do
    ts = now()

    data =
      data
      |> ConversationEvents.commit(:user, :completed)
      |> ConversationEvents.append(:assistant, text)
      |> ensure_response_started(ts)
      |> Map.put(:hearing?, false)

    {:next_state, {:ready, :generating}, data}
  end

  # External interruption already committed the cut reply; don't emit a duplicate.
  defp event({:output_audio_done, _reason, _frame}, {:ready, :discarding}, data),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}}

  defp event({:output_audio_done, reason, _frame}, {:ready, :generating}, data) do
    text = assistant_text(data)

    status =
      case reason do
        "interrupted" -> :interrupted
        "revised" -> :interrupted
        _ -> :completed
      end

    data =
      data
      |> emit_response_stop(if(status == :completed, do: :ok, else: :interrupted))
      |> commit_assistant(status)

    {:next_state, {:ready, :idle}, data,
     [
       {:push, %Frames.AssistantMessage{text: text, interrupted?: status != :completed},
        :downstream}
     ]}
  end

  defp event({:output_audio_done, _reason, _frame}, _state, _data), do: :keep_state_and_data

  defp event({:tool_call, _delegation_id, calls}, _state, data) do
    ids = for call <- calls, is_binary(call[:id]), do: call.id
    pending = Enum.reduce(ids, data.pending_tool_calls, &MapSet.put(&2, &1))
    ToolExecutor.run_async(calls, data.tools, data.context, reply_to: data.reply_to)
    {:keep_state, %{data | pending_tool_calls: pending}}
  end

  defp event({:response_completed, _delegation_id, _inner}, _state, data) do
    data = maybe_flush_tool_results(%{data | step_completed?: true})
    {:keep_state, data}
  end

  defp event({:delegation_created, delegation}, _state, _data),
    do: {:keep_state_and_data, [{:notify, {:delegation, delegation}}]}

  defp event({:error, error}, _state, data) do
    Logger.warning("Nuance Live error: #{inspect(error)}")
    emit_session(data, :error, %{}, %{reason: error})
    fatal? = fatal_error?(error)
    frame = %Frames.Error{processor: __MODULE__, reason: error, fatal?: fatal?}
    {:keep_state, data, [{:push, frame, :upstream}]}
  end

  defp event({:session_closed, reason, _frame}, state, data) do
    Logger.info("Nuance Live session closed: #{inspect(reason)}")
    emit_session(data, :closed, %{}, %{reason: reason})
    data = finish_open_turns(state, data, :completed)
    {:next_state, :connecting, data}
  end

  defp event({:conversation_ended, reason}, state, data) do
    Logger.info("Nuance Live conversation ended: #{inspect(reason)}")
    emit_session(data, :closed, %{}, %{reason: reason})
    data = finish_open_turns(state, data, :completed)
    {:next_state, :connecting, data}
  end

  defp event({:disconnected, reason}, state, data) do
    Logger.warning("Nuance Live disconnected: #{inspect(reason)}")
    emit_session(data, :disconnected, %{}, %{reason: reason})
    data = finish_open_turns(state, data, :failed)
    frame = %Frames.Error{processor: __MODULE__, reason: {:disconnected, reason}, fatal?: true}

    {:next_state, :connecting, data,
     [{:notify, {:status, "Disconnected"}}, {:push, frame, :upstream}]}
  end

  defp event(_event, _state, _data), do: :keep_state_and_data

  defp ready?({:ready, _}), do: true
  defp ready?(_), do: false

  defp maybe_clear_discard({:ready, :discarding}, data, actions),
    do: {:next_state, {:ready, :idle}, %{data | response: nil}, actions}

  defp maybe_clear_discard(_state, data, actions),
    do: {:keep_state, data, actions}

  defp fatal_error?({kind, _, _})
       when kind in [:session_token_failed, :conversation_failed],
       do: true

  defp fatal_error?({kind, _})
       when kind in [:session_token_failed, :conversation_failed, :livekit_signal],
       do: true

  defp fatal_error?(_other), do: false

  defp finish_open_turns(state, data, status) do
    data = ConversationEvents.commit(data, :user, status)

    if state == {:ready, :generating},
      do:
        data
        |> emit_response_stop(if(status == :failed, do: :error, else: :ok))
        |> commit_assistant(status),
      else: %{data | response: nil}
  end

  defp maybe_flush_tool_results(
         %{step_completed?: true, completed_tool_outputs: [_ | _] = outputs} = data
       ) do
    if MapSet.size(data.pending_tool_calls) == 0 do
      outputs
      |> Enum.reverse()
      |> Enum.each(fn {call_id, response} ->
        send_nuance(data, {:json, Protocol.tool_output_frame(call_id, response)})
      end)

      send_nuance(data, {:json, Protocol.response_create_frame()})
      %{data | completed_tool_outputs: [], step_completed?: false}
    else
      data
    end
  end

  defp maybe_flush_tool_results(%{step_completed?: true, completed_tool_outputs: []} = data) do
    if MapSet.size(data.pending_tool_calls) == 0,
      do: %{data | step_completed?: false},
      else: data
  end

  defp maybe_flush_tool_results(data), do: data

  defp maybe_send_initial({:ready, _}, %{sent_initial?: false, started?: true} = data)
       when is_binary(data.initial_say) and data.initial_say != "" do
    send_nuance(
      data,
      {:json,
       Protocol.response_create_frame(
         instructions: "Say this to the user right now: " <> data.initial_say
       )}
    )

    %{data | sent_initial?: true}
  end

  defp maybe_send_initial({:ready, _}, %{sent_initial?: false, started?: true} = data)
       when is_binary(data.initial_prompt) and data.initial_prompt != "" do
    send_nuance(
      data,
      {:json, Protocol.response_create_frame(instructions: data.initial_prompt)}
    )

    %{data | sent_initial?: true}
  end

  defp maybe_send_initial(_state, data), do: data

  defp ensure_user_idle_timer(%{user_idle_timer?: true} = data), do: {[], data}

  defp ensure_user_idle_timer(data),
    do: {[{:timer, :user_idle, @user_idle_ms}], %{data | user_idle_timer?: true}}

  defp assistant_text(data) do
    case get_in(data, [:conversation_events, :pending, :assistant]) do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp commit_assistant(data, status),
    do: ConversationEvents.commit(data, :assistant, status)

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
    ended_at = now()
    duration_ms = max(ended_at - r.started_at, 0)
    duration = System.convert_time_unit(duration_ms, :millisecond, :native)

    latency_ms =
      if r.user_last_at && r.first_audio_at, do: max(r.first_audio_at - r.user_last_at, 0)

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
      provider: :nuance,
      model: "nuance_live",
      voice: data.persona,
      transport: :livekit
    })
    |> Map.merge(extra)
  end

  defp send_nuance(%{send: send}, message) when is_function(send, 1), do: send.(message)
  defp send_nuance(%{session: nil}, _message), do: :ok

  defp send_nuance(%{session: pid}, {:audio, audio, opts}),
    do: Session.send_audio(pid, audio, opts)

  defp send_nuance(%{session: pid}, {:video, packet, codec}),
    do: Session.send_video(pid, packet, codec)

  defp send_nuance(%{session: pid}, {:json, frame}),
    do: Session.send_json(pid, frame)

  defp send_nuance(%{session: pid}, :request_keyframe),
    do: Session.request_keyframe(pid)
end
