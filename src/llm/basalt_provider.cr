module H2code
  module LLM
    # Basalt backend over the OpenAI Chat Completions protocol. Basalt is a
    # local inference engine forked from Strata (MIT, NVIDIA RTX 50 / Blackwell
    # GPUs): `basalt serve --config basalt_config.json` keeps the configured
    # model resident and exposes the same OpenAI-compatible surface — one
    # loaded model (the basalt_config.json alias; any model name is accepted),
    # GET /health `max_context`, a 400 instead of truncation on overflow. So
    # it is StrataProvider under another name; only the registration differs.
    class BasaltProvider < StrataProvider
      DEFAULT_MODEL    = "default"
      DEFAULT_ENDPOINT = "http://127.0.0.1:8080/v1"

      def name : String
        "basalt"
      end
    end

    Provider.register("basalt", "Basalt — local models on your RTX 50 GPU, no API key",
      label: "Local — Basalt", needs_key: false,
      default_endpoint: BasaltProvider::DEFAULT_ENDPOINT,
      default_model: BasaltProvider::DEFAULT_MODEL,
      key_hint: "Optional — only for servers that require a key") do |config, _|
      BasaltProvider.new(
        model: config.basalt_model || BasaltProvider::DEFAULT_MODEL,
        endpoint: config.basalt_endpoint || BasaltProvider::DEFAULT_ENDPOINT,
        api_key: config.basalt_api_key,
      )
    end
  end
end
