# frozen_string_literal: true

class AntigravityAgent::Session
  STATE = AntigravityAgent::STATE
  SYSTEM_ENV = AntigravityAgent::SYSTEM_ENV
  HOME_DIR = "#{STATE}/home"
  CONFIG = "#{HOME_DIR}/.gemini/antigravity-cli"
  UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

  def self.records(text)
    text.each_line.filter_map do |line|
      value = JSON.parse(line)
      value if value.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end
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
    @environment.exec!("mkdir -m 700 #{HOME_DIR} && mkdir -p #{CONFIG}/conversations && install -m 600 /dev/null #{STATE}/stderr", env: SYSTEM_ENV)
    @created = true
    write_file("#{CONFIG}/settings.json", JSON.generate(settings))
    @environment.upload(auth_file, "#{CONFIG}/antigravity-oauth-token") if auth_file
    if prior
      prior.fetch("subagents", {}).merge(prior.fetch("conversation_id") => prior).each do |id, conversation|
        db = "#{CONFIG}/conversations/#{id}.db"
        write_file(db, Base64.strict_decode64(conversation.fetch("database")))
        write_file("#{db}-wal", Base64.strict_decode64(conversation["wal"])) if conversation["wal"]
        conversation.fetch("brain_files", {}).each { |path, data| write_file("#{CONFIG}/brain/#{id}/#{path}", Base64.strict_decode64(data)) }
      end
    end
    @environment.exec!("chown -Rh 65534:65534 #{HOME_DIR}", env: SYSTEM_ENV)
  end

  def collect(id, prior:)
    databases = @environment.exec!("find #{CONFIG}/conversations -maxdepth 1 -type f -name '*.db' -printf '%f\\n'", env: SYSTEM_ENV).output.lines(chomp: true)
    id = File.basename(databases.first, ".db") if id.to_s.empty? && databases.one?
    return { "conversation_id" => id, "transcript" => [] } unless id.is_a?(String) && UUID.match?(id)

    raw = collect_conversation(id, databases, prior).merge("conversation_id" => id)
    children = databases.map { File.basename(it, ".db") }.select { UUID.match?(it) && it != id }
    raw["subagents"] = children.to_h { |child| [ child, collect_conversation(child, databases, prior&.dig("subagents", child)) ] }
    raw
  end

  def close
    @environment.exec!("rm -rf -- #{HOME_DIR} #{STATE}/stderr", env: SYSTEM_ENV) if @created
  end

  private

  def collect_conversation(id, databases, prior)
    raw = { "transcript" => prior&.fetch("transcript") || [] }
    db = "#{CONFIG}/conversations/#{id}.db"
    if databases.include?("#{id}.db")
      raw["database"] = Base64.strict_encode64(download(db))
      raw["wal"] = Base64.strict_encode64(download("#{db}-wal")) if @environment.exec("test -s #{db}-wal", env: SYSTEM_ENV).success?
    end
    brain = "#{CONFIG}/brain/#{id}"
    files = @environment.exec!("if test -d #{brain}; then find #{brain} -type f -printf '%P\\0'; fi", env: SYSTEM_ENV).output.split("\0")
    transcript = ".system_generated/logs/transcript_full.jsonl"
    if files.include?(transcript)
      raw["transcript"] = (raw.fetch("transcript") + self.class.records(download("#{brain}/#{transcript}"))).uniq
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
