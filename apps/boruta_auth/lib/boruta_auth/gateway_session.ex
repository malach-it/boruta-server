defmodule BorutaAuth.GatewaySession do
  @moduledoc false
  @ttl 3600
  @salt "boruta gateway browser session v1"
  @wallet_presentation_prefix "wallet-presentation."
  @wallet_hybrid_prefix "gateway-code.wallet-presentation."
  @verifier_hybrid_prefix "gateway-code.verifier-presentation."
  @hybrid_presentation_flows [
    "wallet_initiated_hybrid_presentation",
    "verifier_initiated_hybrid_presentation"
  ]
  @hybrid_flows ["hybrid_code_id_token" | @hybrid_presentation_flows]
  @code_flows ["authorization_code" | @hybrid_flows]

  def hybrid_presentation_flows, do: @hybrid_presentation_flows
  def hybrid_flows, do: @hybrid_flows
  def code_flows, do: @code_flows

  def new_state(flow) do
    random = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    case flow do
      "wallet_initiated_presentation" -> @wallet_presentation_prefix <> random
      "wallet_initiated_hybrid_presentation" -> @wallet_hybrid_prefix <> random
      "verifier_initiated_hybrid_presentation" -> @verifier_hybrid_prefix <> random
      _ -> random
    end
  end

  def wallet_presentation_state?(@wallet_presentation_prefix <> _random), do: true
  def wallet_presentation_state?(@wallet_hybrid_prefix <> _random), do: true
  def wallet_presentation_state?(_state), do: false

  def hybrid_presentation_state?(
        @wallet_hybrid_prefix <> _,
        "wallet_initiated_hybrid_presentation"
      ),
      do: true

  def hybrid_presentation_state?(
        @verifier_hybrid_prefix <> _,
        "verifier_initiated_hybrid_presentation"
      ),
      do: true

  def hybrid_presentation_state?(_, _), do: false

  def encode(session) do
    Plug.Crypto.encrypt(secret_key_base!(), @salt, session, max_age: @ttl)
  end

  def decode(nil), do: nil

  def decode(value) when is_binary(value) do
    secret = Application.get_env(:boruta_gateway, :session_secret_key_base)

    if is_binary(secret) && byte_size(secret) >= 64 do
      case Plug.Crypto.decrypt(secret, @salt, value, max_age: @ttl) do
        {:ok, session} when is_map(session) -> session
        _ -> nil
      end
    end
  end

  def decode(_value), do: nil

  defp secret_key_base! do
    secret = Application.get_env(:boruta_gateway, :session_secret_key_base)

    if is_binary(secret) && byte_size(secret) >= 64 do
      secret
    else
      raise "gateway cookie sessions require SECRET_KEY_BASE of at least 64 bytes"
    end
  end
end
