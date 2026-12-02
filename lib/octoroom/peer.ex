defmodule Octoroom.Peer do
  @moduledoc false

  # One worker's connection to Cloudflare: its own Cloudflare session and a
  # peer connection, through which the worker's inputs are pulled and its
  # outputs pushed. The room server decides what to push, pull and close;
  # the peer carries it out in order, because a session takes one
  # offer/answer exchange at a time:
  #
  # Push:  add sendonly transceivers -> our offer -> Cloudflare `tracks/new`
  #        -> Cloudflare's answer. Each output's outlet gets a sink once the
  #        connection is up.
  # Pull:  Cloudflare `tracks/new` -> Cloudflare's offer -> our answer ->
  #        Cloudflare `renegotiate`. RTP for each pulled track goes to its
  #        inlet.
  # Close: stop the transceivers -> our offer -> Cloudflare `tracks/close`
  #        -> Cloudflare's answer.
  #
  # Requests of the same kind that queue up while another operation is in
  # flight go to Cloudflare as one call. Cloudflare calls run in tasks, so
  # the peer keeps routing RTP while one is pending (a pull of a track with
  # no packets yet is held ~8 s).
  #
  # The peer reports to the room server as
  # `{:peer_result, worker_id, peer_pid, result}`, where result is
  # `{:pushed, name, session_id}`, `{:pulled, input}`,
  # `{:pull_failed, input, reason}` or `:connected`. A push, renegotiation or close that
  # fails leaves the peer connection's signaling state unknown, so the peer
  # stops instead, and the room server starts the worker's media afresh.
  #
  # If the connection isn't up within @connect_timeout of the first
  # negotiation, or ICE fails, the peer logs why that usually happens (the
  # host blocks outbound UDP) and stops; the room server retries with
  # backoff and eventually gives up.
  #
  # The peer connection itself sits behind `Octoroom.Peer.Media`
  # (`Octoroom.Peer.WebRTC` by default), so tests can run without UDP.

  use GenServer, restart: :temporary

  require Logger

  alias Octoroom.Cloudflare

  @connect_timeout 10_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Pushes output track `name` (Cloudflare track name `cf_track`), played by `outlet`."
  def push(peer, name, cf_track, outlet, kind \\ :audio),
    do: GenServer.cast(peer, {:request, {:push, name, cf_track, outlet, kind}})

  @doc "Pulls `source` (`%{session_id, track_name}`) as input `input`, heard by `inlet`."
  def pull(peer, input, source, inlet),
    do: GenServer.cast(peer, {:request, {:pull, input, source, inlet}})

  @doc "Stops an output (`{:output, name}`) or an input (`{:input, input}`)."
  def close(peer, ref), do: GenServer.cast(peer, {:close, ref})

  @doc "Requests a keyframe (RTCP PLI) on a pulled video input."
  def request_pli(peer, input), do: GenServer.cast(peer, {:request_pli, input})

  @doc "The peer's Cloudflare session id, or nil before its first operation."
  def session(peer), do: GenServer.call(peer, :session)

  ## Server

  @impl true
  def init(opts) do
    # So `terminate/2` closes the peer connection properly when the room
    # stops the peer: Cloudflare then ends the session within seconds,
    # rather than when the connection times out.
    Process.flag(:trap_exit, true)
    media_mod = Map.get(opts, :media, Octoroom.Peer.WebRTC)
    {:ok, media} = media_mod.init(%{cloudflare: opts.cloudflare})

    {:ok,
     %{
       room_id: Map.get(opts, :room_id),
       started: System.monotonic_time(:millisecond),
       worker_id: opts.worker_id,
       server: opts.server,
       connect_timeout: Map.get(opts, :connect_timeout, @connect_timeout),
       # Connection lifecycle: `:idle`, `{:connecting, timer_ref}`, or `:connected`.
       connection: :idle,
       cf: opts.cloudflare,
       media_mod: media_mod,
       media: media,
       session_id: nil,
       queue: [],
       # Active operation: `nil` or
       # `%{id, kind, stage, batch, cancelled, payload}`.
       op: nil,
       # name => %{mid, sink, outlet, track_id, sent: boolean}
       outputs: %{},
       # sender track_id => output name (for routing RTCP PLI back to the worker)
       output_tracks: %{},
       # input => %{mid, ref, inlet}
       inputs: %{},
       # media ref => input
       refs: %{}
     }}
  end

  @impl true
  def handle_call(:session, _from, state), do: {:reply, state.session_id, state}

  @impl true
  def handle_cast({:request, request}, state),
    do: {:noreply, run_next(%{state | queue: state.queue ++ [request]})}

  def handle_cast({:close, ref}, state) do
    queued? = Enum.any?(state.queue, &(request_ref(&1) == ref))

    in_flight? =
      state.op != nil and state.op.kind in [:push, :pull] and
        Enum.any?(state.op.batch, &(request_ref(&1) == ref))

    state =
      cond do
        queued? ->
          %{state | queue: Enum.reject(state.queue, &(request_ref(&1) == ref))}

        in_flight? ->
          put_in(state.op.cancelled, MapSet.put(state.op.cancelled, ref))

        true ->
          close_active(state, ref)
      end

    {:noreply, run_next(state)}
  end

  def handle_cast({:request_pli, input}, state) do
    media =
      case Map.get(state.inputs, input) do
        %{ref: ref} ->
          if function_exported?(state.media_mod, :send_pli, 2),
            do: state.media_mod.send_pli(state.media, ref),
            else: state.media

        nil ->
          state.media
      end

    {:noreply, %{state | media: media}}
  end

  @impl true
  def handle_info({:step, op_id, stage, result}, %{op: %{id: op_id, stage: stage}} = state),
    do: step(state, stage, result)

  def handle_info({:step, _op_id, _stage, _result}, state), do: {:noreply, state}

  # The peer connection (linked) died.
  def handle_info({:EXIT, _pid, reason}, state) when reason != :normal,
    do: stop(state, {:peer_connection_down, reason})

  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}

  def handle_info(
        {:connect_timeout, ref},
        %{connection: {:connecting, {ref, _timer}}} = state
      ) do
    Logger.error(
      "Octoroom worker #{state.worker_id} couldn't connect to Cloudflare within " <>
        "#{state.connect_timeout} ms. Workers need outbound UDP to Cloudflare; " <>
        "check that this host's firewall or network allows it."
    )

    {:stop, {:shutdown, :connect_timeout}, %{state | connection: :idle}}
  end

  def handle_info({:connect_timeout, _timer_ref}, state), do: {:noreply, state}

  def handle_info(message, state) do
    case state.media_mod.handle_info(message, state.media) do
      {:input, ref, media} ->
        case state.refs[ref] do
          nil -> :ok
          input -> deliver(state.inputs[input].inlet, media)
        end

        {:noreply, state}

      {:connected, media} ->
        state = cancel_connect_timer(state)

        :telemetry.execute(
          [:octoroom, :peer, :connect],
          %{duration_ms: System.monotonic_time(:millisecond) - state.started},
          %{room_id: state.room_id, worker_id: state.worker_id}
        )

        report(state, :connected)
        {:noreply, send_sinks(%{state | media: media, connection: :connected})}

      {:failed, _media} ->
        Logger.error(
          "Octoroom worker #{state.worker_id}'s connection to Cloudflare failed " <>
            "(workers need outbound UDP to Cloudflare)"
        )

        {:stop, {:shutdown, :connection_failed}, cancel_connect_timer(state)}

      {:pli, track_ids, media} ->
        if is_binary(state.room_id) and is_binary(state.worker_id) do
          for track_id <- track_ids,
              name = state.output_tracks[track_id],
              name != nil do
            Octoroom.Worker.send(state.room_id, state.worker_id, {:octoroom, :video_pli, name})
          end
        end

        {:noreply, %{state | media: media}}

      {:ignore, media} ->
        {:noreply, %{state | media: media}}
    end
  end

  @impl true
  def terminate(_reason, state) do
    cancel_connect_timer(state)
    state.media_mod.close(state.media)
  end

  ## Operations

  defp run_next(%{op: nil, queue: [head | _]} = state) do
    kind = elem(head, 0)
    {batch, rest} = Enum.split_with(state.queue, &(elem(&1, 0) == kind))
    state = %{state | queue: rest}

    case batch_ready(state, kind, batch) do
      [] ->
        run_next(state)

      batch ->
        op = %{
          id: make_ref(),
          kind: kind,
          stage: :starting,
          batch: batch,
          cancelled: MapSet.new(),
          payload: nil
        }

        start(%{state | op: op})
    end
  end

  defp run_next(state), do: state

  # Closes of refs that have no mid (never pushed or pulled) need nothing.
  defp batch_ready(_state, :close, batch), do: Enum.filter(batch, &elem(&1, 2))
  defp batch_ready(_state, _kind, batch), do: batch

  defp start(%{session_id: nil} = state) do
    cf = state.cf
    state = put_in(state.op.stage, :session)
    task(state, :session, fn -> Cloudflare.new_session(cf) end)
  end

  defp start(%{op: %{kind: :push, batch: batch}} = state) do
    kinds = for {:push, _name, _cf_track, _outlet, kind} <- batch, do: kind
    offer_arg = if Enum.all?(kinds, &(&1 == :audio)), do: length(batch), else: kinds
    {:ok, offer, slots, media} = state.media_mod.offer_sendonly(state.media, offer_arg)
    items = Enum.zip(batch, slots)

    tracks =
      for {{:push, _name, cf_track, _, _}, slot} <- items,
          do: %{mid: slot.mid, track_name: cf_track}

    {cf, session} = {state.cf, state.session_id}
    state = %{state | media: media, op: %{state.op | stage: :pushed, payload: %{items: items}}}
    task(state, :pushed, fn -> Cloudflare.push_tracks(cf, session, offer, tracks) end)
  end

  defp start(%{op: %{kind: :pull, batch: batch}} = state) do
    sources = for {:pull, _input, source, _inlet} <- batch, do: source
    {cf, session} = {state.cf, state.session_id}
    state = put_in(state.op.stage, :pulled)
    task(state, :pulled, fn -> Cloudflare.pull_tracks(cf, session, sources) end)
  end

  defp start(%{op: %{kind: :close, batch: batch}} = state) do
    mids = for {:close, _ref, mid} <- batch, do: mid
    {:ok, offer, media} = state.media_mod.stop_and_offer(state.media, mids)
    {cf, session} = {state.cf, state.session_id}
    state = %{state | media: media, op: %{state.op | stage: :closed}}
    task(state, :closed, fn -> Cloudflare.close_tracks(cf, session, mids, offer) end)
  end

  defp step(state, :session, {:ok, session_id}) do
    media = state.media_mod.session_created(state.media, session_id)
    {:noreply, start(%{state | session_id: session_id, media: media})}
  end

  defp step(
         %{op: %{kind: :push, payload: %{items: items}}} = state,
         :pushed,
         {:ok, %{sdp: answer}}
       ) do
    case state.media_mod.apply_answer(state.media, answer) do
      {:ok, media} ->
        state =
          Enum.reduce(items, %{state | media: media}, fn
            {{:push, name, _cf_track, outlet, _kind}, slot}, state ->
              track_id = Map.get(slot, :track_id)

              output = %{
                mid: slot.mid,
                sink: slot.sink,
                outlet: outlet,
                track_id: track_id,
                sent: false
              }

              report(state, {:pushed, name, state.session_id})
              state = put_in(state.outputs[name], output)

              if track_id,
                do: put_in(state.output_tracks[track_id], name),
                else: state
          end)

        refs = for {{:push, name, _, _, _}, _} <- items, do: {:output, name}
        {:noreply, state |> await_connection() |> send_sinks() |> finish(refs)}

      {:error, reason} ->
        stop(state, {:push_failed, reason})
    end
  end

  defp step(%{op: %{kind: :pull, batch: batch}} = state, :pulled, {:ok, %{tracks: pulled} = resp}) do
    by_source =
      Map.new(batch, fn {:pull, input, src, inlet} ->
        {{src.session_id, src.track_name}, {input, inlet}}
      end)

    {added, failed} =
      Enum.reduce(pulled, {[], []}, fn t, {added, failed} ->
        case by_source[{t.session_id, t.track_name}] do
          nil -> {added, failed}
          {input, _} when is_map_key(t, :error) -> {added, [{input, t.error} | failed]}
          {input, inlet} -> {[{input, inlet, t.mid} | added], failed}
        end
      end)

    mentioned = MapSet.new(Enum.map(added, &elem(&1, 0)) ++ Enum.map(failed, &elem(&1, 0)))

    missing =
      for {:pull, input, _, _} <- batch,
          not MapSet.member?(mentioned, input),
          do: {input, :missing}

    for {input, reason} <- failed ++ missing, do: report(state, {:pull_failed, input, reason})

    cond do
      added == [] ->
        {:noreply, finish(state, [])}

      resp.renegotiate and is_binary(resp.sdp) ->
        case state.media_mod.answer_offer(state.media, resp.sdp) do
          {:ok, answer, refs, media} ->
            {cf, session} = {state.cf, state.session_id}

            op = %{
              state.op
              | stage: :renegotiated,
                payload: %{added: Enum.reverse(added), refs: refs}
            }

            state = %{state | media: media, op: op}

            {:noreply,
             task(state, :renegotiated, fn -> Cloudflare.renegotiate(cf, session, answer) end)}

          {:error, reason} ->
            stop(state, {:answer_failed, reason})
        end

      true ->
        for {input, _, _} <- added, do: report(state, {:pull_failed, input, :no_offer})
        {:noreply, finish(state, [])}
    end
  end

  defp step(%{op: %{kind: :pull, batch: batch}} = state, :pulled, {:error, reason}) do
    for {:pull, input, _, _} <- batch, do: report(state, {:pull_failed, input, reason})
    {:noreply, finish(state, [])}
  end

  defp step(
         %{op: %{kind: :pull, payload: %{added: added, refs: op_refs}}} = state,
         :renegotiated,
         :ok
       ) do
    media = state.media_mod.renegotiated(state.media)
    state = await_connection(state)

    state =
      Enum.reduce(added, %{state | media: media}, fn {input, inlet, mid}, state ->
        ref = Map.get(op_refs, mid, mid)
        report(state, {:pulled, input})

        %{
          state
          | inputs: Map.put(state.inputs, input, %{mid: mid, ref: ref, inlet: inlet}),
            refs: Map.put(state.refs, ref, input)
        }
      end)

    {:noreply, finish(state, Enum.map(added, &{:input, elem(&1, 0)}))}
  end

  defp step(%{op: %{kind: :close}} = state, :closed, {:ok, %{sdp: answer}})
       when is_binary(answer) do
    case state.media_mod.apply_answer(state.media, answer) do
      {:ok, media} -> {:noreply, finish(%{state | media: media}, [])}
      {:error, reason} -> stop(state, {:close_failed, reason})
    end
  end

  defp step(state, stage, {:error, reason}), do: stop(state, {:"#{stage}_failed", reason})

  defp step(state, stage, other), do: stop(state, {:"#{stage}_failed", {:unexpected, other}})

  # Ends the operation. Any refs cancelled during *this* operation that
  # succeeded are closed now; refs that failed are discarded with the op so
  # they cannot poison later retries.
  defp finish(%{op: op} = state, succeeded_refs) do
    late = Enum.filter(op.cancelled, &(&1 in succeeded_refs))
    state = %{state | op: nil}
    state = Enum.reduce(late, state, &close_active(&2, &1))
    run_next(state)
  end

  defp close_active(state, {:output, name} = ref) do
    case Map.pop(state.outputs, name) do
      {nil, _} ->
        state

      {output, outputs} ->
        output_tracks =
          if output[:track_id],
            do: Map.delete(state.output_tracks, output.track_id),
            else: state.output_tracks

        %{
          state
          | outputs: outputs,
            output_tracks: output_tracks,
            queue: state.queue ++ [{:close, ref, output.mid}]
        }
    end
  end

  defp close_active(state, {:input, input} = ref) do
    case Map.pop(state.inputs, input) do
      {nil, _} ->
        state

      {i, inputs} ->
        %{
          state
          | inputs: inputs,
            refs: Map.delete(state.refs, i.ref),
            queue: state.queue ++ [{:close, ref, i.mid}]
        }
    end
  end

  # After the first negotiation, the connection has a while to come up.
  defp await_connection(%{connection: :idle} = state) do
    ref = make_ref()
    timer = Process.send_after(self(), {:connect_timeout, ref}, state.connect_timeout)
    %{state | connection: {:connecting, {ref, timer}}}
  end

  defp await_connection(state), do: state

  defp cancel_connect_timer(%{connection: {:connecting, {_ref, timer}}} = state) do
    Process.cancel_timer(timer)
    %{state | connection: :idle}
  end

  defp cancel_connect_timer(state), do: state

  # Outlets get their sink once the connection is up, so their first packet
  # reaches Cloudflare and the track can be pulled.
  defp send_sinks(%{connection: :connected} = state) do
    outputs =
      Map.new(state.outputs, fn
        {name, %{sent: false} = o} ->
          send(o.outlet, {:octoroom_sink, o.sink})
          {name, %{o | sent: true}}

        other ->
          other
      end)

    %{state | outputs: outputs}
  end

  defp send_sinks(state), do: state

  defp deliver(inlet, {:rtp, packet}), do: send(inlet, {:octoroom_rtp, packet})

  defp deliver(inlet, {:video_rtp, packet, codec}),
    do: send(inlet, {:octoroom_video_rtp, packet, codec})

  defp deliver(inlet, {:pcm, frame}), do: send(inlet, {:octoroom_pcm, self(), frame})

  defp request_ref({:push, name, _, _, _}), do: {:output, name}
  defp request_ref({:pull, input, _, _}), do: {:input, input}
  defp request_ref({:close, ref, _}), do: ref

  defp stop(state, reason) do
    Logger.warning("Octoroom peer for worker #{state.worker_id} stopping: #{inspect(reason)}")
    {:stop, {:shutdown, reason}, state}
  end

  defp report(state, result),
    do: send(state.server, {:peer_result, state.worker_id, self(), result})

  defp task(state, stage, fun) do
    peer = self()
    op_id = state.op.id

    Task.Supervisor.start_child(Octoroom.TaskSupervisor, fn ->
      result =
        try do
          fun.()
        rescue
          error -> {:error, {:exception, Exception.message(error)}}
        end

      send(peer, {:step, op_id, stage, result})
    end)

    state
  end
end

defmodule Octoroom.Peer.Media do
  @moduledoc false

  # The peer connection under an `Octoroom.Peer`. Functions run in the
  # peer's process and may block briefly (gathering host candidates).

  @type state :: term
  @typedoc "Where an outlet sends its frames: RTP through a peer connection, or a function of PCM/video RTP."
  @type sink :: {:rtp, pid, term} | {:pcm, (binary -> term)} | {:video_rtp, (term -> term)}

  @callback init(%{cloudflare: map}) :: {:ok, state}
  @callback session_created(state, session_id :: String.t()) :: state
  @doc "Adds sendonly transceivers (`n` audio, or a list of `:audio | :video` kinds). Returns the complete offer and one slot per transceiver."
  @callback offer_sendonly(state, pos_integer | [:audio | :video]) ::
              {:ok, sdp :: String.t(), [%{mid: String.t(), sink: sink}], state}
  @callback apply_answer(state, sdp :: String.t()) :: {:ok, state} | {:error, term}
  @doc "Answers Cloudflare's offer. Returns the answer and, per mid, the ref its RTP arrives under."
  @callback answer_offer(state, sdp :: String.t()) ::
              {:ok, sdp :: String.t(), %{String.t() => term}, state} | {:error, term}
  @doc "Cloudflare has the answer to the last offer."
  @callback renegotiated(state) :: state
  @callback stop_and_offer(state, mids :: [String.t()]) :: {:ok, sdp :: String.t(), state}
  @callback send_pli(state, ref :: term) :: state
  @callback handle_info(term, state) ::
              {:input, ref :: term, {:rtp, term} | {:video_rtp, term, term} | {:pcm, binary}}
              | {:pli, [term], state}
              | {:connected, state}
              | {:failed, state}
              | {:ignore, state}
  @callback close(state) :: term
  @optional_callbacks [send_pli: 2]
end
