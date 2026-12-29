require "../spec_helper"
require "../support/mock_http_transport"

# Scripted transport: first chat attempt gets the Strata-family overflow 400
# (which names the exact allowed budget — Basalt is a Strata fork), the retry
# streams a normal SSE answer.
class BasaltOverflowTransport < H2code::HttpTransport
  property calls = 0
  property last_body : String? = nil

  def request(method : String, uri : URI, headers : HTTP::Headers, body : String? = nil, timeout : Time::Span? = nil) : HTTP::Client::Response
    HTTP::Client::Response.new(200, body: %({"data":[]}))
  end

  def request_stream(method : String, uri : URI, headers : HTTP::Headers,
                     body : String, session : Session,
                     & : HTTP::Client::Response, IO ->)
    @calls += 1
    @last_body = body
    if @calls == 1
      err = %({"error":{"message":"prompt (19055 tokens) + max tokens (64219) exceeds the context (65536); requests are never truncated. Send a smaller max_tokens (at most 46473 here), or add fit_max_tokens"}})
      io = IO::Memory.new(err)
      yield HTTP::Client::Response.new(400, body_io: io), io
    else
      sse = %q(data: {"id":"1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":"OK"},"finish_reason":null}]}) + "\n\ndata: [DONE]\n\n"
      response = HTTP::Client::Response.new(200, body_io: IO::Memory.new(sse))
      yield response, response.body_io
    end
  end
end

# Basalt is a keyless local backend (a Strata fork for RTX 50 GPUs,
# OpenAI-compatible /v1). Verify the registry surface, config wiring, context
# discovery from /health and the overflow retry inherited from Strata.

describe "H2code::LLM Basalt provider" do
  it "registers in the Provider registry" do
    H2code::LLM::Provider.known_provider?("basalt").should be_true
    info = H2code::LLM::Provider.providers.find(&.name.==("basalt")).not_nil!
    info.needs_key?.should be_false
    info.hidden?.should be_false
  end

  it "is always configured (local keyless server)" do
    config = H2code::Config::Config.new
    config.provider_configured?("basalt").should be_true
  end

  it "builds without a key and defaults to the local endpoint" do
    config = H2code::Config::Config.new
    reg = H2code::LLM::Provider.find("basalt").not_nil!
    provider = reg.builder.call(config, nil).as(H2code::LLM::OpenAIChatProvider)
    provider.name.should eq("basalt")
    provider.token.should eq("")
    provider.model_name.should eq("default")
    provider.base_url.should eq("http://127.0.0.1:8080/v1")
  end

  it "passes the configured endpoint, model and api key through" do
    config = H2code::Config::Config.new
    config.basalt_endpoint = "http://gpu:8081/v1"
    config.basalt_model = "qwen4"
    config.basalt_api_key = "secret"
    reg = H2code::LLM::Provider.find("basalt").not_nil!
    provider = reg.builder.call(config, nil).as(H2code::LLM::OpenAIChatProvider)
    provider.base_url.should eq("http://gpu:8081/v1")
    provider.model_name.should eq("qwen4")
    provider.token.should eq("secret")
  end

  it "keeps the Strata config apart from Basalt's" do
    config = H2code::Config::Config.new
    config.provider_name = "basalt"
    H2code::Setup.apply_fields(config, "basalt", nil, "http://gpu:8081/v1", "qwen4")
    config.basalt_endpoint.should eq("http://gpu:8081/v1")
    config.basalt_model.should eq("qwen4")
    config.strata_endpoint.should be_nil
    config.strata_model.should be_nil
    config.maya_endpoint.should be_nil
  end

  it "reads BASALT_* env vars" do
    with_tmpdir do |dir|
      clean_env do
        ENV["BASALT_API_KEY"] = "k"
        ENV["BASALT_ENDPOINT"] = "http://gpu:8081/v1"
        ENV["BASALT_MODEL"] = "qwen4"
        # No file at this path: every value comes from the environment.
        config = H2code::Config::Config.load(File.join(dir, "config.json"))
        config.basalt_api_key.should eq("k")
        config.basalt_endpoint.should eq("http://gpu:8081/v1")
        config.basalt_model.should eq("qwen4")
      end
    end
  end

  it "maps thinking 'off' to reasoning_effort=none (inherited from Strata)" do
    provider = H2code::LLM::BasaltProvider.new
    provider.thinking_effort = "off"
    request = provider.build_request([] of H2code::LLM::Message, nil)
    request.reasoning_effort.should eq("none")
  end

  it "discovers the engine context limit from /health" do
    transport = H2code::MockHttpTransport.new
    transport.response_body = %({"status":"ok","max_context":65536,"loaded":true})
    provider = H2code::LLM::BasaltProvider.new(transport: transport)
    provider.fetch_context_limit.should eq(65536)
    # Memoized: a second call makes no further requests.
    provider.fetch_context_limit.should eq(65536)
  end

  it "retries once with the exact budget parsed from the Strata-family overflow 400" do
    transport = BasaltOverflowTransport.new
    provider = H2code::LLM::BasaltProvider.new(transport: transport)
    provider.max_context_tokens = 65_536
    result = provider.chat([H2code::LLM::Message.user("hi")], nil) { |_part| }
    result.text.should eq("OK")
    transport.calls.should eq(2)
    transport.last_body.to_s.should contain(%("max_tokens":46473))
  end
end

# Scoped ENV mutation: restores (or clears) each BASALT_* variable afterwards.
private def clean_env(&)
  keys = %w[BASALT_API_KEY BASALT_ENDPOINT BASALT_MODEL]
  saved = keys.to_h { |k| {k, ENV[k]?} }
  begin
    yield
  ensure
    saved.each do |k, v|
      if v
        ENV[k] = v
      else
        ENV.delete(k)
      end
    end
  end
end
