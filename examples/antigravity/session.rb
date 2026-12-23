# frozen_string_literal: true

class AntigravityAgent::Session
  UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

  # Stderr may share a line with an event.
  def self.record(line)
    JSON.parse(line[/\{".*\}/].to_s)
  rescue JSON::ParserError
    nil
  end

  def self.recover(history)
    prior = JSON.parse(history)
    id = prior["conversation_id"] if prior.is_a?(Hash)
    raise Lemans::ConfigError, "antigravity: invalid conversation ID in recovery history" unless id.is_a?(String) && UUID.match?(id)

    elapsed = prior.dig("timing", "executor_elapsed_seconds")
    unless elapsed.is_a?(Numeric) && elapsed.finite? && elapsed >= 0 && prior["model"].is_a?(String) && prior["pricing"].is_a?(Hash) &&
           prior["streams"].is_a?(Array) && prior["streams"].all? { |s| s.is_a?(Array) && s.all?(Hash) }
      raise Lemans::ConfigError, "antigravity: invalid native session checkpoint"
    end
    children = prior.fetch("subagents", {})
    unless children.is_a?(Hash) && children.keys.all? { |key| UUID.match?(key) && key != id }
      raise Lemans::ConfigError, "antigravity: invalid subagent checkpoint"
    end
    [ prior, *children.values ].each { |conversation| validate_checkpoint!(conversation) }
    prior
  rescue JSON::ParserError, ArgumentError, TypeError, KeyError
    raise Lemans::ConfigError, "antigravity: invalid native session checkpoint"
  end

  def self.validate_checkpoint!(conversation)
    unless conversation.is_a?(Hash) && conversation["transcript"].is_a?(Array) && conversation["transcript"].all?(Hash) &&
           Base64.strict_decode64(conversation.fetch("database")).start_with?("SQLite format 3\0")
      raise Lemans::ConfigError, "antigravity: invalid native session checkpoint"
    end
    Base64.strict_decode64(conversation["wal"]) if conversation["wal"]
    files = conversation.fetch("brain_files", {})
    raise Lemans::ConfigError, "antigravity: invalid recovery files" unless files.is_a?(Hash)
    files.each do |path, data|
      raise Lemans::ConfigError, "antigravity: invalid recovery file path" unless brain_file?(path)
      Base64.strict_decode64(data)
    end
  end

  def self.brain_file?(path)
    parts = path.split("/", -1)
    parts.any? && !path.include?("\0") && (parts & [ "", ".", ".." ]).empty? && parts.first(2) != %w[.system_generated logs]
  end

  def initialize(environment)
    @environment = environment
  end

  def prepare(auth_file, settings, prior:)
    @config = @environment.exec!('cd "$HOME/.gemini/antigravity-cli" && mkdir -p conversations && pwd').output.chomp
    @existing = databases
    write_file("#{@config}/settings.json", JSON.generate(settings.merge(read_settings)))
    if auth_file
      @token = "#{@config}/antigravity-oauth-token"
      @environment.upload(auth_file, @token)
    end
    if prior
      prior.fetch("subagents", {}).merge(prior.fetch("conversation_id") => prior).each do |id, conversation|
        @existing.delete("#{id}.db")
        db = "#{@config}/conversations/#{id}.db"
        write_file(db, Base64.strict_decode64(conversation.fetch("database")))
        write_file("#{db}-wal", Base64.strict_decode64(conversation["wal"])) if conversation["wal"]
        conversation.fetch("brain_files", {}).each { |path, data| write_file("#{@config}/brain/#{id}/#{path}", Base64.strict_decode64(data)) }
      end
    end
  end

  def collect(id, prior:)
    current = databases - @existing
    id = File.basename(current.first, ".db") if id.to_s.empty? && current.one?
    return { "conversation_id" => id, "transcript" => [] } unless id.is_a?(String) && UUID.match?(id) && !@existing.include?("#{id}.db")

    raw = collect_conversation(id, current, prior).merge("conversation_id" => id)
    children = current.map { File.basename(it, ".db") }.select { UUID.match?(it) && it != id }
    raw["subagents"] = children.to_h { |child| [ child, collect_conversation(child, current, prior&.dig("subagents", child)) ] }
    raw
  end

  def close
    @environment.exec!("rm -f #{Shellwords.escape(@token)}") if @token
  end

  private

  def databases
    @environment.exec!("find #{Shellwords.escape(@config)}/conversations -maxdepth 1 -type f -name '*.db' -printf '%f\\n'").output.lines(chomp: true)
  end

  def read_settings
    path = "#{@config}/settings.json"
    return {} unless @environment.exec("test -e #{Shellwords.escape(path)}").success?

    JSON.parse(download(path), symbolize_names: true)
  rescue JSON::ParserError => e
    raise Lemans::ConfigError, "antigravity: invalid settings.json in agent.setup: #{e.message}"
  end

  def collect_conversation(id, databases, prior)
    raw = { "transcript" => prior&.fetch("transcript") || [] }
    db = "#{@config}/conversations/#{id}.db"
    if databases.include?("#{id}.db")
      raw["database"] = Base64.strict_encode64(download(db))
      raw["wal"] = Base64.strict_encode64(download("#{db}-wal")) if @environment.exec("test -s #{Shellwords.escape(db)}-wal").success?
    end
    brain = "#{@config}/brain/#{id}"
    dir = Shellwords.escape(brain)
    files = @environment.exec!("if test -d #{dir}; then find #{dir} -type f -printf '%P\\0'; fi").output.split("\0")
    transcript = ".system_generated/logs/transcript_full.jsonl"
    if files.include?(transcript)
      raw["transcript"] = (raw.fetch("transcript") + download("#{brain}/#{transcript}").each_line.filter_map { self.class.record(it) }).uniq
    end
    raw["brain_files"] = files.select { self.class.brain_file?(it) }.to_h { |path| [ path, Base64.strict_encode64(download("#{brain}/#{path}")) ] }
    raw
  end

  def download(path)
    Tempfile.create("lemans-agy") do |file|
      @environment.download(path, file.path)
      File.binread(file.path)
    end
  end

  def write_file(path, bytes)
    Tempfile.create("lemans-agy") do |file|
      file.binmode
      file.write(bytes)
      file.flush
      @environment.upload(file.path, path)
    end
  end
end
