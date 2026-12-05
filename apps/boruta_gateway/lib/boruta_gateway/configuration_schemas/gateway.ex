defmodule BorutaGateway.ConfigurationSchemas.GatewaySchema do
  @moduledoc false

  alias ExJsonSchema.Schema

  def gateway do
    %{
      "type" => "object",
      "properties" => %{
        "authorize" => %{"type" => "boolean"},
        "oauth_session_wallet_uri" => %{"type" => ["string", "null"]},
        "oauth_session_client_id" => %{"type" => ["string", "null"]},
        "oauth_session_redirect_uri" => %{"type" => ["string", "null"]},
        "oauth_session_flow" => %{
          "type" => "string",
          "enum" => [
            "implicit",
            "authorization_code",
            "hybrid_code_id_token",
            "verifier_initiated_hybrid_presentation",
            "wallet_initiated_hybrid_presentation",
            "verifiable_presentation",
            "wallet_initiated_presentation"
          ]
        },
        "forward_basic_auth_token" => %{"type" => "boolean"},
        "authorization_type" => %{
          "type" => "string",
          "pattern" => "^(oauth_bearer|oauth_session|oauth_server_session|http_basic)$"
        },
        "error_content_type" => %{"type" => "string"},
        "forbidden_response" => %{"type" => "string"},
        "unauthorized_response" => %{"type" => "string"},
        "forwarded_token_private_key" => %{"type" => "string"},
        "forwarded_token_public_key" => %{"type" => "string"},
        "forwarded_token_secret" => %{"type" => "string"},
        "forwarded_token_signature_alg" => %{"type" => "string"},
        "mtls_enabled" => %{"type" => "boolean"},
        "scheme" => %{"type" => "string", "pattern" => "^(http|https)$"},
        "host" => %{"type" => "string"},
        "port" => %{"type" => "number"},
        "uris" => %{
          "type" => "array",
          "items" => %{
            "type" => "string"
          }
        },
        "strip_uri" => %{"type" => "boolean"},
        "rate_limit_enabled" => %{"type" => "boolean"},
        "rate_limit_count" => %{"type" => "number"},
        "rate_limit_time_unit" => %{
          "type" => "string",
          "pattern" => "^(millisecond|second|minute)$"
        },
        "rate_limit_penality" => %{"type" => "number"},
        "rate_limit_timeout" => %{"type" => "number"},
        "rate_limit_memory_length" => %{"type" => "number"},
        "required_scopes" => %{
          "type" => "object",
          "patternProperties" => %{
            "(GET|POST|PUT|HEAD|OPTIONS|PATCH|DELETE|\\*)" => %{
              "type" => "array",
              "items" => %{
                "type" => "string",
                "pattern" => ".+"
              },
              "minItems" => 1
            }
          },
          "additionalProperties" => false
        }
      },
      "required" => ["scheme", "host", "port", "uris"]
    }
    |> Schema.resolve()
  end

  def microgateway do
    %{
      "type" => "object",
      "properties" => %{
        "node_name" => %{"type" => "string"},
        "oauth_session_wallet_uri" => %{"type" => ["string", "null"]},
        "oauth_session_client_id" => %{"type" => ["string", "null"]},
        "oauth_session_redirect_uri" => %{"type" => ["string", "null"]},
        "oauth_session_flow" => %{
          "type" => "string",
          "enum" => [
            "implicit",
            "authorization_code",
            "hybrid_code_id_token",
            "verifier_initiated_hybrid_presentation",
            "wallet_initiated_hybrid_presentation",
            "verifiable_presentation",
            "wallet_initiated_presentation"
          ]
        },
        "authorize" => %{"type" => "boolean"},
        "forward_basic_auth_token" => %{"type" => "boolean"},
        "authorization_type" => %{
          "type" => "string",
          "pattern" => "^(oauth_bearer|oauth_session|oauth_server_session|http_basic)$"
        },
        "error_content_type" => %{"type" => "string"},
        "forbidden_response" => %{"type" => "string"},
        "unauthorized_response" => %{"type" => "string"},
        "forwarded_token_private_key" => %{"type" => "string"},
        "forwarded_token_public_key" => %{"type" => "string"},
        "forwarded_token_secret" => %{"type" => "string"},
        "forwarded_token_signature_alg" => %{"type" => "string"},
        "mtls_enabled" => %{"type" => "boolean"},
        "scheme" => %{"type" => "string", "pattern" => "^(http|https)$"},
        "host" => %{"type" => "string"},
        "port" => %{"type" => "number"},
        "uris" => %{
          "type" => "array",
          "items" => %{
            "type" => "string"
          }
        },
        "strip_uri" => %{"type" => "boolean"},
        "rate_limit_enabled" => %{"type" => "boolean"},
        "rate_limit_count" => %{"type" => "number"},
        "rate_limit_time_unit" => %{
          "type" => "string",
          "pattern" => "^(millisecond|second|minute)$"
        },
        "rate_limit_penality" => %{"type" => "number"},
        "rate_limit_timeout" => %{"type" => "number"},
        "rate_limit_memory_length" => %{"type" => "number"},
        "required_scopes" => %{
          "type" => "object",
          "patternProperties" => %{
            "(GET|POST|PUT|HEAD|OPTIONS|PATCH|DELETE|\\*)" => %{
              "type" => "array",
              "items" => %{
                "type" => "string",
                "pattern" => ".+"
              },
              "minItems" => 1
            }
          },
          "additionalProperties" => false
        }
      },
      "required" => ["node_name", "scheme", "host", "port", "uris"]
    }
    |> Schema.resolve()
  end
end
