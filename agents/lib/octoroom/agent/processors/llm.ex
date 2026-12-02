defmodule Octoroom.Agent.Processors.LLM do
  @moduledoc """
  Streams the LLM's reply for each `LLMContext`.

  Implemented as an `Octoroom.Agent.Processor.StateMachine` with states
  `:idle`, `:speculating`, and `{:streaming, task_key}` (where `task_key` is
  `:reply` or a promoted `:preemptive`).

  Pushes `LLMResponseStart`, `LLMText` as text arrives, then `ToolCalls` if
  the model called tools, then `LLMResponseEnd`. Text after the first tool
  call isn't spoken: what came before it is the preamble ("let me check").
  An interruption kills the request.

  Options: `:provider` (`:google`, `:openrouter`, `:openai`) and `:model`,
  both needed; `:reasoning_effort`, `:max_tokens`, `:provider_options`,
  `:stream` (default `true`), `:token` (defaults to `OPENAI_API_KEY` for `:openai`;
  ReqLLM providers read their own keys), and `:request`, a
  `fn opts, emit -> {:ok, response} | {:error, reason} end` that replaces the
  provider (for tests; `emit.({:text_delta, text})` streams text, as the
  providers' `on_event` callback does).
  """

  use Octoroom.Agent.Processor.StateMachine

  require Logger

  alias Octoroom.Agent.Cascaded.LLM

  @impl true
  def init(opts, ctx) do
    opts = opts |> LLM.normalize_opts() |> Map.new()

    with {:ok, request} <- request(opts) do
      provider = Map.get(opts, :provider)

      if is_pid(Map.get(ctx, :runner)) and not Map.has_key?(opts, :request) do
        warm_connection(provider)
      end

      {:ok, :idle,
       %{
         provider: provider,
         model: Map.get(opts, :model),
         request: request,
         stream?: Map.get(opts, :stream, true),
         tool_call_seen?: false,
         spoke?: false,
         preemptive: nil
       }}
    end
  end

  defp request(%{request: request}) when is_function(request, 2), do: {:ok, request}

  defp request(%{provider: provider, model: model} = opts)
       when is_atom(provider) and not is_nil(provider) and is_binary(model),
       do: {:ok, provider_request(provider, opts)}

  defp request(%{provider: provider}) when is_atom(provider) and not is_nil(provider),
    do: {:error, {:no_model, __MODULE__}}

  defp request(_opts), do: {:error, {:no_provider, __MODULE__}}

  defp provider_request(provider, opts) do
    token = Map.get(opts, :token) || if(provider == :openai, do: System.get_env("OPENAI_API_KEY"))

    base = [
      provider: provider,
      token: token,
      model: Map.fetch!(opts, :model),
      max_tokens: Map.get(opts, :max_tokens),
      reasoning_effort: Map.get(opts, :reasoning_effort),
      provider_options: Map.get(opts, :provider_options)
    ]

    fn request, emit ->
      request = Keyword.merge(base, request)

      if Keyword.get(request, :stream, true),
        do: LLM.stream_turn(Keyword.put(request, :on_event, emit)),
        else: LLM.run_turn(request)
    end
  end

  # Provider events are wrapped: a stream's own `{:done, metadata}` event must
  # not look like the task finishing.
  defp wrap(emit), do: fn event -> emit.({:llm_event, event}) end

  @impl true
  # Never clobber an active reply with a late speculative request.
  def handle_event(%Frames.PreemptiveLLMContext{}, {:streaming, _key}, _data),
    do: :keep_state_and_data

  def handle_event(
        %Frames.PreemptiveLLMContext{messages: messages, tools: tools},
        _idle_or_speculating,
        data
      ) do
    request = data.request
    tools = tools || []
    opts = [input: messages, tools: tools, stream: data.stream?]

    meta = %{
      provider: data.provider,
      model: data.model,
      stream: data.stream?,
      preemptive: true,
      turn_id: nil,
      message_count: length(messages),
      tool_count: length(tools)
    }

    preemptive = %{
      key: preemptive_key(messages, tools),
      events: [],
      done: nil
    }

    {:next_state, :speculating, %{data | preemptive: preemptive},
     [{:async, :preemptive, fn emit -> request.(opts, wrap(emit)) end, meta}]}
  end

  def handle_event(%Frames.LLMContext{messages: messages, tools: tools}, state, data) do
    tools = tools || []

    if state == :speculating and preemptive_match?(data.preemptive, messages, tools) do
      promote_preemptive(data)
    else
      cancel = if state == :speculating, do: [{:cancel, :preemptive}], else: []
      request = data.request
      opts = [input: messages, tools: tools, stream: data.stream?]

      meta = %{
        provider: data.provider,
        model: data.model,
        stream: data.stream?,
        message_count: length(messages),
        tool_count: length(tools)
      }

      {:next_state, {:streaming, :reply},
       %{data | tool_call_seen?: false, spoke?: false, preemptive: nil},
       cancel ++
         [
           {:push, %Frames.LLMResponseStart{}, :downstream},
           {:async, :reply, fn emit -> request.(opts, wrap(emit)) end, meta}
         ]}
    end
  end

  def handle_event(%Frames.UserStartedSpeaking{} = frame, :speculating, data) do
    {:next_state, :idle, %{data | preemptive: nil},
     [{:cancel, :preemptive}, {:push, frame, :downstream}]}
  end

  def handle_event(%Frames.Interruption{}, _state, data),
    do: {:next_state, :idle, reset_turn(data)}

  # Speculative task events while still unpromoted.
  def handle_event(
        {:async, :preemptive, {:llm_event, event}},
        :speculating,
        %{preemptive: p} = data
      ),
      do: {:keep_state, %{data | preemptive: %{p | events: [event | p.events]}}}

  def handle_event(
        {:async, :preemptive, {:done, {:ok, _} = result}},
        :speculating,
        %{preemptive: p} = data
      ),
      do: {:keep_state, %{data | preemptive: %{p | done: {:done, result}}}}

  def handle_event({:async, :preemptive, {status, _reason}}, :speculating, data)
      when status in [:done, :failed],
      do: {:next_state, :idle, %{data | preemptive: nil}}

  # Active reply events (either `:reply` or a promoted `:preemptive`).
  def handle_event({:async, key, {:llm_event, event}}, {:streaming, key}, data) do
    {actions, data} = apply_llm_event(event, data)
    {:keep_state, data, actions}
  end

  def handle_event({:async, key, {:done, {:ok, response}}}, {:streaming, key}, data) do
    actions = finish_response(response, data)
    {:next_state, :idle, reset_turn(data), actions}
  end

  def handle_event({:async, key, {status, reason}}, {:streaming, key}, data)
      when status in [:done, :failed] do
    Logger.warning("LLM request failed: #{inspect(reason)}")

    {:next_state, :idle, reset_turn(data),
     [
       {:notify, {:status, "Voice issue"}},
       {:error, reason, false},
       {:push, %Frames.LLMResponseEnd{}, :downstream}
     ]}
  end

  defp apply_llm_event({:text_delta, text}, %{tool_call_seen?: false} = data)
       when is_binary(text) and text != "",
       do: {[{:push, %Frames.LLMText{text: text}, :downstream}], %{data | spoke?: true}}

  defp apply_llm_event({:tool_call_delta, _call}, data),
    do: {[], %{data | tool_call_seen?: true}}

  defp apply_llm_event(_other, data), do: {[], data}

  defp finish_response(response, data) do
    text =
      if data.stream? or Map.get(response, :text, "") in [nil, ""],
        do: [],
        else: [{:push, %Frames.LLMText{text: response.text}, :downstream}]

    calls =
      case Map.get(response, :function_calls, []) do
        [] ->
          []

        calls ->
          frame = %Frames.ToolCalls{
            calls: calls,
            continuation: Map.get(response, :continuation, []),
            provider: data.provider,
            spoke?: data.spoke? or text != []
          }

          [{:push, frame, :downstream}]
      end

    text ++ calls ++ [{:push, %Frames.LLMResponseEnd{}, :downstream}]
  end

  defp promote_preemptive(%{preemptive: p} = data) do
    data = %{data | tool_call_seen?: false, spoke?: false, preemptive: nil}

    {event_actions, data} =
      p.events
      |> Enum.reverse()
      |> Enum.reduce({[], data}, fn event, {acc, d} ->
        {more, d} = apply_llm_event(event, d)
        {acc ++ more, d}
      end)

    case p.done do
      nil ->
        {:next_state, {:streaming, :preemptive}, data,
         [{:push, %Frames.LLMResponseStart{}, :downstream} | event_actions]}

      {:done, {:ok, response}} ->
        done_actions = finish_response(response, data)

        {:next_state, :idle, reset_turn(data),
         [{:push, %Frames.LLMResponseStart{}, :downstream} | event_actions ++ done_actions]}
    end
  end

  defp reset_turn(data), do: %{data | tool_call_seen?: false, spoke?: false, preemptive: nil}

  defp preemptive_match?(%{key: key}, messages, tools),
    do: key == preemptive_key(messages, tools)

  defp preemptive_match?(_preemptive, _messages, _tools), do: false

  defp preemptive_key(messages, tools) when is_list(messages) and messages != [] do
    {prefix, [last]} = Enum.split(messages, -1)
    {length(tools), prefix, normalize_last_message(last)}
  end

  defp preemptive_key(messages, tools), do: {length(tools), messages, nil}

  defp normalize_last_message(%{role: role, content: text}) when is_binary(text),
    do: {role, normalize_text(text)}

  defp normalize_last_message(other), do: other

  defp normalize_text(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}\s]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp warm_connection(provider) do
    case warm_url(provider) do
      nil ->
        :ok

      url ->
        Task.start(fn ->
          try do
            Finch.build(:head, url)
            |> Finch.request(ReqLLM.Application.finch_name(), receive_timeout: 3_000)
          rescue
            _ -> :ok
          catch
            _, _ -> :ok
          end
        end)
    end
  end

  defp warm_url(:openai), do: "https://api.openai.com/v1/models"
  defp warm_url(:openrouter), do: "https://openrouter.ai/api/v1/models"
  defp warm_url(:google), do: "https://generativelanguage.googleapis.com/v1beta/models"
  defp warm_url(:anthropic), do: "https://api.anthropic.com/v1/models"
  defp warm_url(:groq), do: "https://api.groq.com/openai/v1/models"
  defp warm_url(:cerebras), do: "https://api.cerebras.ai/v1/models"
  defp warm_url(_other), do: nil
end
