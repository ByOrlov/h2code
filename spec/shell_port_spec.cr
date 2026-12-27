require "./spec_helper"

describe H2code::ShellPort do
  port = H2code::ShellPort.default

  {% if flag?(:win32) %}
    it "resolves to native cmd.exe without probing at startup" do
      port.name.should eq("cmd")
      port.program.should eq("cmd.exe")
      port.shell_args("echo hi").should eq(["/d", "/s", "/c", "echo hi"])
    end
  {% else %}
    it "wraps the command in -c argv" do
      port.shell_args("echo hi").should eq(["-c", "echo hi"])
    end

    it "reports an honest interpreter name backed by a real executable" do
      {"bash", "sh"}.should contain(port.name)
      File.executable?(port.program).should be_true
      if port.name == "bash"
        port.program.should contain("bash")
      else
        port.program.should eq("/bin/sh")
      end
    end

    it "defaults the SHELL env var to the resolved program" do
      port.env_shell.should eq(port.program)
    end

    it "env_path keeps ambient entries first and appends only real dirs" do
      original = ENV["PATH"]?
      begin
        ENV["PATH"] = "/usr/bin:/bin"
        dirs = port.env_path.split(':')
        dirs.first(2).should eq(["/usr/bin", "/bin"])
        appended = dirs[2..]
        appended.each do |d|
          File.directory?(d).should be_true
          appended.count(d).should eq(1)
        end
      ensure
        original ? (ENV["PATH"] = original) : ENV.delete("PATH")
      end
    end

    it "env_path does not duplicate entries already on PATH" do
      original = ENV["PATH"]?
      begin
        ENV["PATH"] = "/usr/bin:/bin:/usr/local/bin"
        dirs = port.env_path.split(':')
        dirs.uniq.size.should eq(dirs.size)
      ensure
        original ? (ENV["PATH"] = original) : ENV.delete("PATH")
      end
    end
  {% end %}

  it "exposes model-facing guidance naming the interpreter" do
    port.guidance.should contain(port.name)
    port.guidance.size.should be > 10
  end

  it "runs a command and propagates its exit code" do
    status = port.spawn("exit 7", Hash(String, String?).new, Dir.current).wait
    status.exit_code.should eq(7)
  end
end

describe H2code::Tools::Tool do
  it "exposes a shell port composition root" do
    H2code::Tools::Tool::SHELL_PORT.name.size.should be > 0
  end
end

describe H2code::Tools::Bash do
  it "embeds the resolved shell into the tool description" do
    bash = H2code::Tools::Bash.new("/tmp")
    bash.description.should contain("`#{H2code::Tools::Tool::SHELL_PORT.name}`")
    bash.description.should contain(H2code::Tools::Tool::SHELL_PORT.guidance)
  end
end
