defmodule Octoroom.Agent.Processors.TTS do
  @moduledoc """
  Speaks `Text` frames.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:idle`, `:speaking`, and `:between_chunks`.

  For each chunk it pushes `TTSStarted` (first chunk of a response),
  `TTSText`, `OutputAudio` as the audio streams in, and `TTSStopped` when the
  response is done. Chunks that arrive while one is synthesizing are queued
  and sent as one request, so the voice keeps its prosody across sentences.
  `LLMResponseEnd` and `End` wait in order behind the audio before them.

  Options are `Octoroom.Agent.TTS`'s: `:provider` and `:model` (both needed),
  `:voice`, `:api_key` and the provider's own, with
  `:output_sample_rate` as the provider's `:sample_rate`. It connects the
  provider once (`Octoroom.Agent.TTS.connect/2`), for those that keep a
  connection. Also
  `:chunk_timeout_ms`, and `:synthesize`, a
  `fn text, on_audio -> :ok | {:error, reason} end` that replaces the
  provider (for tests).
  """

  use Octoroom.Agent.Processor.StateMachine

  require Logger

  alias Octoroom.Agent.TTS

  @chunk_timeout_ms 15_000

  @impl true
  def init(opts, _ctx) do
    {synthesize, opts} = Keyword.pop(opts, :synthesize)
    {chunk_timeout_ms, opts} = Keyword.pop(opts, :chunk_timeout_ms, @chunk_timeout_ms)

    with {:ok, synthesize, info} <- synthesizer(synthesize, opts) do
      {:ok, :idle,
       %{
         synthesize: synthesize,
         provider: info.provider,
         model: info.model,
         voice: info.voice,
         chunk_timeout_ms: chunk_timeout_ms,
         # Ordered FIFO of `{:text, binary}` and `{:marker, frame}` while speaking,
         # so text from a later response never jumps ahead of an earlier end marker.
         pending: []
       }}
    end
  end

  defp synthesizer(synthesize, opts) when is_function(synthesize, 2),
    do: {:ok, synthesize, %{provider: nil, model: opts[:model], voice: opts[:voice]}}

  defp synthesizer(nil, opts) do
    {rate, opts} = Keyword.pop(opts, :output_sample_rate)
    opts = put_present(opts, :sample_rate, rate)

    with {:ok, module, opts} <- TTS.resolve(opts),
         {:ok, opts} <- TTS.connect(module, opts) do
      info = %{
        provider: provider_name(module),
        model: Keyword.get(opts, :model),
        voice: Keyword.get(opts, :voice)
      }

      {:ok, fn text, on_audio -> TTS.stream_with(module, text, on_audio, opts) end, info}
    end
  end

  defp provider_name(module) do
    Enum.find_value(TTS.providers(), module, fn {name, provider} ->
      if provider == module, do: name
    end)
  end

  defp put_present(opts, _key, nil), do: opts
  defp put_present(opts, key, value), do: Keyword.put(opts, key, value)

  @impl true
  def state_enter(:speaking, new, data) when new != :speaking,
    do: {:keep_state, data, [{:cancel_timer, :chunk_timeout}]}

  def state_enter(_old, _new, _data), do: :keep_state_and_data

  @impl true
  def handle_event(%Frames.Text{text: text}, state, data) do
    if String.trim(text) == "" do
      :keep_state_and_data
    else
      case state do
        :speaking ->
          {:keep_state, %{data | pending: data.pending ++ [{:text, text}]}}

        :idle ->
          {:next_state, :speaking, data, speak_actions(text, true, data)}

        :between_chunks ->
          {:next_state, :speaking, data, speak_actions(text, false, data)}
      end
    end
  end

  # Response markers wait in order behind any audio before them.
  def handle_event(%module{} = frame, :speaking, data)
      when module in [Frames.LLMResponseEnd, Frames.End],
      do: {:keep_state, %{data | pending: data.pending ++ [{:marker, frame}]}}

  def handle_event(%module{} = frame, :between_chunks, data)
      when module in [Frames.LLMResponseEnd, Frames.End],
      do:
        {:next_state, :idle, data,
         [{:push, %Frames.TTSStopped{}, :downstream}, {:push, frame, :downstream}]}

  def handle_event(%Frames.Interruption{}, _state, data),
    do: {:next_state, :idle, %{data | pending: []}}

  def handle_event({:async, :speak, {:audio, audio}}, :speaking, _data)
      when is_binary(audio) and audio != "",
      do: {:keep_state_and_data, [{:push, %Frames.OutputAudio{audio: audio}, :downstream}]}

  def handle_event({:async, :speak, {:done, :ok}}, :speaking, data),
    do: drain_pending(data, [])

  def handle_event({:async, :speak, {:done, {:error, reason}}}, :speaking, data),
    do: chunk_failed(reason, data)

  def handle_event({:async, :speak, {:failed, reason}}, :speaking, data),
    do: chunk_failed(reason, data)

  def handle_event({:timer, :chunk_timeout}, :speaking, data) do
    case chunk_failed(:tts_chunk_timeout, data) do
      {:next_state, next, data, actions} ->
        {:next_state, next, data, [{:cancel, :speak} | actions]}

      {:keep_state, data, actions} ->
        {:keep_state, data, [{:cancel, :speak} | actions]}
    end
  end

  defp speak_actions(text, emit_started?, data) do
    synthesize = data.synthesize

    task = fn emit ->
      synthesize.(text, fn
        audio when is_binary(audio) and audio != "" -> emit.({:audio, audio})
        _other -> :ok
      end)
    end

    started = if emit_started?, do: [{:push, %Frames.TTSStarted{}, :downstream}], else: []

    meta = %{
      provider: data.provider,
      model: data.model,
      voice: data.voice,
      chars: String.length(text)
    }

    started ++
      [
        {:push, %Frames.TTSText{text: text}, :downstream},
        {:async, :speak, task, meta},
        {:timer, :chunk_timeout, data.chunk_timeout_ms}
      ]
  end

  defp chunk_failed(reason, data) do
    Logger.warning("TTS chunk failed: #{inspect(reason)}")
    drain_pending(data, [{:error, reason, false}])
  end

  # Speaks contiguous queued text before the next marker; otherwise releases
  # leading markers in order and then speaks any text queued for a later turn.
  defp drain_pending(data, actions), do: drain_pending(data.pending, true, actions, data)

  defp drain_pending([], in_response?, actions, data) do
    next = if in_response?, do: :between_chunks, else: :idle
    {:next_state, next, %{data | pending: []}, actions}
  end

  defp drain_pending([{:text, _} | _] = pending, in_response?, actions, data) do
    {texts, rest} = Enum.split_while(pending, &match?({:text, _}, &1))
    joined = Enum.map_join(texts, " ", fn {:text, t} -> t end)

    {:keep_state, %{data | pending: rest},
     actions ++ speak_actions(joined, not in_response?, data)}
  end

  defp drain_pending([{:marker, frame} | rest], in_response?, actions, data) do
    stopped = if in_response?, do: [{:push, %Frames.TTSStopped{}, :downstream}], else: []
    drain_pending(rest, false, actions ++ stopped ++ [{:push, frame, :downstream}], data)
  end
end
