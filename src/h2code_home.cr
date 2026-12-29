require "genagent/home"

module H2code
  # Thin wrapper around the genagent shard's home resolution
  # (`GenAgent::Home`). H2Code configures it at startup — env `H2CODE_HOME`,
  # default dir `~/.h2code` (see src/h2code.cr). This wrapper keeps the
  # historical `H2code::H2codeHome` entry point for host call sites.
  module H2codeHome
    def self.fallback : String?
      GenAgent::Home.fallback
    end

    def self.fallback=(path : String?) : Nil
      GenAgent::Home.fallback = path
    end

    def self.path : String
      GenAgent::Home.path
    end

    # Variant for call sites that received the user's home directory through
    # dependency injection (constructor argument).
    def self.path_for(home_dir : String) : String
      GenAgent::Home.path_for(home_dir)
    end
  end
end