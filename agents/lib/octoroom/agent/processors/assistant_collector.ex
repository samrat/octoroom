defmodule Octoroom.Agent.Processors.AssistantCollector do
  @moduledoc """
  Collects the assistant's reply and sends it back to the context as an
  `AssistantMessage` once it's known how much of it people heard.

  Place it last, after TTS. Text from rounds that end in tool calls (a
  spoken preamble such as "let me check", or the tools stage's progress
  message) joins the final reply.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:idle`, `:collecting`, `:tool_round`, `:playing_held`, and
  `:awaiting_flush`.

  ## What was said

  The LLM's text arrives long before its audio has played, so the reply's
  text alone doesn't say what people heard. The collector keeps a ledger of
  the reply as it passes: each `TTSText` chunk and how many ms of
  `OutputAudio` followed it. Then:

    * **The reply plays to the end.** The message goes upstream when its
      audio should have finished (`LLMResponseEnd` comes as soon as the
      audio is made, often seconds earlier), with the full text. Meanwhile
      an `AssistantDraft` with that text goes upstream at `LLMResponseEnd`,
      so a reply that starts while it plays knows what's being said.
    * **An interruption cuts it off.** The runner flushes the output and
      pushes `AudioFlushed` with how many ms never played. What was queued
      minus that is how far playback got; the ledger turns that into text:
      whole chunks that played, and the share of the words of the chunk that
      was playing, in proportion to how much of its audio played. That goes
      upstream marked `interrupted?: true`. If no `AudioFlushed` comes
      within `:flush_timeout_ms`, it assumes everything queued was heard.

  Before any audio, nothing was heard, so an interrupted reply's text is
  empty. With `voice: false` (no TTS) the text is what was said: an
  interrupted reply keeps what the LLM wrote before the interruption.

  Options: `:voice` (default true), `:flush_timeout_ms` (1000),
  `:playout_margin_ms` (100, added to the expected end of playback).
  """

  use Octoroom.Agent.Processor.StateMachine

  @impl true
  def init(opts, _ctx) do
    {:ok, :idle,
     %{
       voice: Keyword.get(opts, :voice, true),
       flush_timeout_ms: Keyword.get(opts, :flush_timeout_ms, 1_000),
       playout_margin_ms: Keyword.get(opts, :playout_margin_ms, 100),
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
       # The reply's text as the LLM wrote it.
       text: "",
       # The ledger: `{text, ms}` per TTS chunk, newest first.
       chunks: [],
       audio_ms: 0.0,
       # When the reply's audio should finish playing (monotonic ms).
       play_end: nil,
       # A finished reply whose audio may still be playing: its full text.
       held: nil,
       # An interrupted reply waiting for `AudioFlushed`.
       cut: nil
     }}
  end

  @impl true
  def state_enter(:playing_held, _new, data),
    do: {:keep_state, %{data | held: nil}, [{:cancel_timer, :played}]}

  def state_enter(:awaiting_flush, _new, data),
    do: {:keep_state, %{data | cut: nil}, [{:cancel_timer, :flush_timeout}]}

  def state_enter(_old, _new, _data), do: :keep_state_and_data

  @impl true
  # A round after tool calls continues the reply, separated by a space.
  def handle_event(%Frames.LLMResponseStart{} = frame, :tool_round, data) do
    text = if data.text == "", do: "", else: String.trim_trailing(data.text) <> " "
    {:next_state, :collecting, %{data | text: text}, [{:push, frame, :downstream}]}
  end

  # A new reply while the last one still plays, without an interruption:
  # the last one goes first.
  def handle_event(%Frames.LLMResponseStart{} = frame, :playing_held, data) do
    effects = [message(data.held, false), {:push, frame, :downstream}]
    {:next_state, :collecting, reset_ledger(%{data | text: ""}), effects}
  end

  # A new reply before an interrupted reply's AudioFlushed arrived: settle the
  # cut reply first so Context's pending slot stays aligned.
  def handle_event(%Frames.LLMResponseStart{} = frame, :awaiting_flush, %{cut: cut} = data) do
    effects = [cut_message(cut, cut.audio_ms), {:push, frame, :downstream}]
    {:next_state, :collecting, reset_ledger(%{data | text: ""}), effects}
  end

  def handle_event(%Frames.LLMResponseStart{} = frame, _state, data) do
    text = if data.text == "", do: "", else: String.trim_trailing(data.text) <> " "
    {:next_state, :collecting, %{data | text: text}, [{:push, frame, :downstream}]}
  end

  def handle_event(%Frames.LLMText{text: text} = frame, state, data)
      when state in [:collecting, :tool_round] do
    # Progress speech arrives as " message" between rounds.
    text = if data.text == "", do: String.trim_leading(text), else: text
    {:keep_state, %{data | text: data.text <> text}, [{:push, frame, :downstream}]}
  end

  def handle_event(%Frames.TTSText{text: text} = frame, state, data)
      when state in [:collecting, :tool_round] do
    {:keep_state, %{data | chunks: [{text, 0.0} | data.chunks]}, [{:push, frame, :downstream}]}
  end

  def handle_event(
        %Frames.OutputAudio{audio: audio, sample_rate: rate} = frame,
        state,
        data
      )
      when state in [:collecting, :tool_round] do
    ms = byte_size(audio) * 1_000 / (rate * 2)

    chunks =
      case data.chunks do
        [{text, chunk_ms} | rest] -> [{text, chunk_ms + ms} | rest]
        [] -> [{"", ms}]
      end

    # The output plays queued audio back to back, and starts again when
    # audio arrives after it ran dry.
    now = data.clock.()
    play_end = max(now, data.play_end || now) + ms

    {:keep_state, %{data | chunks: chunks, audio_ms: data.audio_ms + ms, play_end: play_end},
     [{:push, frame, :downstream}]}
  end

  def handle_event(%Frames.ToolCalls{} = frame, :collecting, data),
    do: {:next_state, :tool_round, data, [{:push, frame, :downstream}]}

  def handle_event(%Frames.LLMResponseEnd{} = frame, :tool_round, data),
    do: {:keep_state, data, [{:push, frame, :downstream}]}

  def handle_event(%Frames.LLMResponseEnd{} = frame, :collecting, data) do
    text = String.trim(data.text)
    data = %{data | text: ""}

    if data.voice and data.audio_ms > 0 do
      wait = max(0, round(data.play_end - data.clock.())) + data.playout_margin_ms
      draft = {:push, %Frames.AssistantDraft{text: text}, :upstream}

      {:next_state, :playing_held, %{data | held: text},
       [{:push, frame, :downstream}, draft, {:timer, :played, wait}]}
    else
      {:next_state, :idle, reset_ledger(data),
       [{:push, frame, :downstream}, message(text, false)]}
    end
  end

  def handle_event(%Frames.Interruption{}, state, data)
      when state in [:collecting, :tool_round, :playing_held] do
    full = if state == :playing_held, do: data.held, else: String.trim(data.text)
    data = %{data | text: ""}

    cond do
      not data.voice ->
        {:next_state, :idle, reset_ledger(data), [message(full, true)]}

      data.audio_ms == 0 ->
        {:next_state, :idle, reset_ledger(data), [message("", true)]}

      true ->
        cut = %{full: full, chunks: Enum.reverse(data.chunks), audio_ms: data.audio_ms}

        {:next_state, :awaiting_flush, %{reset_ledger(data) | cut: cut},
         [{:timer, :flush_timeout, data.flush_timeout_ms}]}
    end
  end

  def handle_event(%Frames.Interruption{}, _state, _data), do: :keep_state_and_data
  def handle_event({:upstream, %Frames.Interruption{}}, _state, _data), do: :keep_state_and_data

  def handle_event(
        %Frames.AudioFlushed{dropped_ms: dropped} = frame,
        :awaiting_flush,
        %{cut: cut} = data
      ) do
    played = cut.audio_ms - (dropped || 0)

    {:next_state, :idle, data, [cut_message(cut, played), {:push, frame, :downstream}]}
  end

  def handle_event(
        {:upstream, %Frames.AudioFlushed{dropped_ms: dropped} = frame},
        :awaiting_flush,
        %{cut: cut} = data
      ) do
    played = cut.audio_ms - (dropped || 0)

    {:next_state, :idle, data, [cut_message(cut, played), {:push, frame, :upstream}]}
  end

  def handle_event({:timer, :played}, :playing_held, data),
    do: {:next_state, :idle, reset_ledger(data), [message(data.held, false)]}

  # No report of what played: assume everything queued was heard.
  def handle_event({:timer, :flush_timeout}, :awaiting_flush, %{cut: cut} = data),
    do: {:next_state, :idle, data, [cut_message(cut, cut.audio_ms)]}

  @doc """
  The text of `chunks` (`{text, ms}`, oldest first) that `played_ms` of
  audio covers: whole chunks, then the share of the next chunk's words that
  its played audio covers, rounded down. Chunks with no audio weren't heard.
  """
  def spoken(chunks, played_ms) do
    {parts, _left} =
      Enum.reduce_while(chunks, {[], played_ms}, fn
        {_text, ms}, acc when ms <= 0 ->
          {:cont, acc}

        {text, ms}, {parts, left} when left >= ms ->
          {:cont, {[text | parts], left - ms}}

        {text, ms}, {parts, left} ->
          words = String.split(text)
          heard = Enum.take(words, floor(length(words) * max(left, 0) / ms))
          {:halt, {[Enum.join(heard, " ") | parts], 0}}
      end)

    parts
    |> Enum.reverse()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  # A cut reply that played to the end wasn't cut short after all.
  defp cut_message(cut, played_ms) do
    if played_ms >= cut.audio_ms - 1,
      do: message(cut.full, false),
      else: message(spoken(cut.chunks, played_ms), true)
  end

  defp message(text, interrupted?),
    do: {:push, %Frames.AssistantMessage{text: text, interrupted?: interrupted?}, :upstream}

  defp reset_ledger(data), do: %{data | chunks: [], audio_ms: 0.0, play_end: nil}
end
