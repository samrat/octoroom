defmodule Octoroom.Agent.Processors.STTTurns do
  @moduledoc """
  Turn taking by the STT provider's own endpointing.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:idle`, `:speaking`, and `:finalizing`.

  The user's turn ends with each non-empty final `Transcription` from the
  STT stage, which this stage replaces with one carrying a `turn_id`, after
  `UserStoppedSpeaking`. Barge-in happens once per stretch of speech, on
  whichever comes first: `VADUserStartedSpeaking` or an interim transcript
  (the VAD can miss speech that the STT provider hears). Without a VAD, a
  stretch lasts until the turn's final transcript.

  Options:

    * `:interrupt` (default `true`): `false` leaves out the `Interruption` and
      pushes only `UserStartedSpeaking`, for an agent's per-speaker front ends,
      where the agent decides who may interrupt.
    * `:vad` (default `true`): whether a VAD stage runs upstream.
    * `:finalize_on_vad` (default: the value of `:vad`): when `true`,
      `VADUserStoppedSpeaking` pushes `FinalizeTranscript` upstream if speech
      hasn't finalized yet, instead of waiting on the STT provider's silence
      timeout.
    * `:preemptive` (default: the value of `:finalize_on_vad`): when `true` and
      a non-empty interim transcript was seen, `VADUserStoppedSpeaking` also
      pushes `PreemptiveTranscription` downstream so the LLM can start while
      STT finalizes.
  """

  use Octoroom.Agent.Processor.StateMachine

  @impl true
  def init(opts, _ctx) do
    vad? = Keyword.get(opts, :vad, true)
    finalize_on_vad? = Keyword.get(opts, :finalize_on_vad, vad?)

    {:ok, :idle,
     %{
       interrupt?: Keyword.get(opts, :interrupt, true),
       finalize_on_vad?: finalize_on_vad?,
       preemptive?: Keyword.get(opts, :preemptive, finalize_on_vad?),
       last_interim: nil,
       turn_id: 0
     }}
  end

  @impl true
  def handle_event(%Frames.VADUserStartedSpeaking{} = frame, :speaking, data),
    do: {:keep_state, %{data | last_interim: nil}, [{:push, frame, :downstream}]}

  def handle_event(%Frames.VADUserStartedSpeaking{} = frame, _idle_or_finalizing, data) do
    {:next_state, :speaking, %{data | last_interim: nil},
     [{:push, frame, :downstream} | barge_in_actions(frame.source, data)]}
  end

  # Each stretch of speech can barge in. Moving to `:finalizing` lets a new
  # `VADUserStartedSpeaking` barge in again (e.g. after a breath that never
  # became a transcript) while ignoring late `InterimTranscription` frames from
  # the stretch that just ended.
  def handle_event(%Frames.VADUserStoppedSpeaking{} = frame, :speaking, data) do
    finalize =
      if data.finalize_on_vad?,
        do: [{:push, %Frames.FinalizeTranscript{}, :upstream}],
        else: []

    preemptive =
      if data.preemptive? and is_binary(data.last_interim) and data.last_interim != "",
        do: [
          {:push, %Frames.PreemptiveTranscription{text: data.last_interim, source: frame.source},
           :downstream}
        ],
        else: []

    {:next_state, :finalizing, %{data | last_interim: nil},
     [{:push, frame, :downstream} | finalize ++ preemptive]}
  end

  def handle_event(%Frames.VADUserStoppedSpeaking{} = frame, _state, data),
    do: {:keep_state, %{data | last_interim: nil}, [{:push, frame, :downstream}]}

  def handle_event(%Frames.InterimTranscription{text: text} = frame, :idle, data) do
    actions =
      [
        {:push, frame, :downstream},
        {:notify, {:transcription, %{status: "partial", text: text}}}
      ] ++ barge_in_actions(frame.source, data)

    # Also with a VAD: speech the VAD misses (it can, with the agent's voice
    # in the room) still barges in once the transcript shows it.
    {:next_state, :speaking, %{data | last_interim: text}, actions}
  end

  def handle_event(%Frames.InterimTranscription{text: text} = frame, :speaking, data) do
    {:keep_state, %{data | last_interim: text},
     [
       {:push, frame, :downstream},
       {:notify, {:transcription, %{status: "partial", text: text}}}
     ]}
  end

  def handle_event(%Frames.InterimTranscription{text: text} = frame, :finalizing, _data) do
    {:keep_state_and_data,
     [
       {:push, frame, :downstream},
       {:notify, {:transcription, %{status: "partial", text: text}}}
     ]}
  end

  def handle_event(%Frames.Transcription{turn_id: nil, text: ""}, _state, data),
    do: {:next_state, :idle, %{data | last_interim: nil}}

  def handle_event(
        %Frames.Transcription{turn_id: nil, text: text, source: source} = frame,
        _state,
        data
      ) do
    turn_id = data.turn_id + 1

    {:next_state, :idle, %{data | last_interim: nil, turn_id: turn_id},
     [
       {:notify, {:transcription, %{status: "final", text: text}}},
       {:notify, {:status, "Thinking"}},
       {:push, %Frames.UserStoppedSpeaking{turn_id: turn_id, source: source}, :downstream},
       # The same frame, numbered: what earlier stages put on it stays.
       {:push, %{frame | turn_id: turn_id}, :downstream}
     ]}
  end

  defp barge_in_actions(source, data) do
    interruption =
      if data.interrupt?, do: [{:push, %Frames.Interruption{}, :downstream}], else: []

    [{:push, %Frames.UserStartedSpeaking{source: source}, :downstream} | interruption]
  end
end
