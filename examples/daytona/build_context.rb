# frozen_string_literal: true

require "digest"
require "open3"
require "tempfile"
require "tmpdir"

module Lemans
  module Environments
    class Daytona
      class BuildContext
        def initialize(dockerfile)
          @root = dockerfile.dirname
          @dockerfile = dockerfile.basename.to_s
          @recipe = literal_bases(dockerfile.binread)
          ignore = @root.join("#{@dockerfile}.dockerignore")
          ignore = @root.join(".dockerignore") unless ignore.file?
          rules = ignore.file? ? ignore_rules(ignore) : []
          @entries = Dir.glob("**/*", File::FNM_DOTMATCH, base: @root).reject do |path|
            next true if path == "."
            next false if path == @dockerfile || path == ignore.basename.to_s

            ignored?(path, rules)
          end
        end

        def digest
          sha = Digest::SHA256.new
          sha << @dockerfile << "\0"
          @entries.each do |name|
            path = @root.join(name)
            stat = name == @dockerfile ? path.stat : path.lstat
            sha << name << "\0" << stat.ftype << "\0" << stat.mode.to_s << "\0"
            if stat.file?
              sha << (name == @dockerfile ? Digest::SHA256.digest(@recipe) : Digest::SHA256.file(path).digest)
            end
            sha << path.readlink.to_s << "\0" if stat.symlink?
          end
          sha.hexdigest
        end

        def with_archive
          Tempfile.create([ "lemans-context", ".tar" ], binmode: true) do |file|
            Dir.mktmpdir("lemans-dockerfile") do |dir|
              recipe = File.join(dir, @dockerfile)
              File.binwrite(recipe, @recipe)
              original = @root.join(@dockerfile).stat
              File.chmod(original.mode, recipe)
              File.utime(original.mtime, original.mtime, recipe)
              paths = @entries - [ @dockerfile ]
              _, error, status = Open3.capture3("tar", "-cf", file.path, "-C", @root.to_s, "--no-recursion", "--null", "-T", "-",
                "-C", dir, "--", @dockerfile, stdin_data: paths.map { "#{it}\0" }.join)
              raise InfrastructureError, "daytona: could not archive build context: #{error}" unless status.success?
            end

            yield file
          end
        end

        private

        # Daytona seeds each FROM before Docker interprets global ARG defaults.
        def literal_bases(source)
          from = /^[ \t]*FROM[ \t]+(?:--\S+[ \t]+)*(\S+)/i
          header = source.partition(from).first
          defaults = header.scan(/^[ \t]*ARG[ \t]+([A-Za-z_]\w*)=(["']?)([\w.\/:@+-]+)\2[ \t]*$/i).to_h { |name, _, value| [ name, value ] }
          return source if defaults.empty?

          lines = source.lines
          heredocs = []
          continued = false
          escape = header[/^#[ \t]*escape[ \t]*=[ \t]*([\\`])/i, 1] || "\\"
          lines.each do |line|
            if heredocs.any?
              heredocs.shift if line.chomp.sub(/^\t*/, "") == heredocs.first
              next
            end
            next if line.strip.empty? || line.lstrip.start_with?("#")

            if !continued && (base = line.match(from))
              line[base.begin(1)...base.end(1)] = base[1].gsub(/\$\{([A-Za-z_]\w*)\}|\$([A-Za-z_]\w*)/) do |variable|
                defaults.fetch(Regexp.last_match(1) || Regexp.last_match(2), variable)
              end
            elsif continued || line.match?(/^[ \t]*(RUN|COPY|ADD)[ \t]/i)
              # Content copied by a heredoc may itself be a Dockerfile.
              heredocs.concat(line.scan(/(?:^|[ \t])\d*<<-?(["']?)([\w.-]+)\1(?=\s|$)/).map(&:last))
            end
            continued = line.rstrip.end_with?(escape)
          end
          lines.join
        end

        def ignore_rules(file)
          file.readlines(chomp: true).filter_map do |line|
            next if line.start_with?("#") || line.strip.empty?

            pattern = line.strip
            include_path = pattern.start_with?("!")
            pattern = Pathname(pattern.delete_prefix("!")).cleanpath.to_s.delete_prefix("/")
            [ pattern, include_path ] unless pattern == "."
          end
        end

        def ignored?(path, rules)
          return false if rules.empty?

          parents = Pathname(path).ascend.map(&:to_s)
          rule = rules.reverse_each.find do |pattern, _|
            parents.any? { File.fnmatch?(pattern, it, File::FNM_PATHNAME | File::FNM_DOTMATCH) }
          end
          rule && !rule.last
        end
      end
    end
  end
end
