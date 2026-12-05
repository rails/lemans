# frozen_string_literal: true

class CodexAgent::RPCSession
  def self.open(argv, cwd:, env: {})
    Open3.popen2(env, *argv, chdir: cwd, pgroup: true, err: File::NULL) do |input, output, process|
      session = new(input, output, process)
      begin
        yield session
      ensure
        session.close
      end
    end
  end

  def initialize(input, output, process = nil)
    @input = input
    @output = output
    @process = process
    @id = 0
    @pending = []
  end

  def close
    return if @input.closed?

    @input.close
    Process.kill("KILL", -@process.pid) if @process && !@process.join(2)
    @process&.join
  rescue Errno::ESRCH
    @process.join
  end

  def notify(method) = write(method:)

  def request(method, params)
    @id += 1
    write(id: @id, method:, params:)
    loop do
      message = receive
      if message["id"] == @id && !message.key?("method")
        raise Lemans::InfrastructureError, "codex #{method}: #{message.dig('error', 'message')}" if message["error"]

        return message.fetch("result")
      end
      @pending << message
    end
  end

  def read = @pending.shift || receive

  private

  def write(message)
    @input.puts(JSON.generate(message))
    @input.flush
  rescue Errno::EPIPE
    raise Lemans::InfrastructureError, "codex: RPC connection closed"
  end

  def receive
    line = @output.gets
    raise Lemans::InfrastructureError, "codex: RPC connection closed" unless line

    message = JSON.parse(line)
    if message.key?("id") && message.key?("method")
      raise Lemans::InfrastructureError, "codex: unexpected server request #{message['method']}"
    end

    message
  rescue JSON::ParserError
    raise Lemans::InfrastructureError, "codex: invalid RPC response"
  end
end
