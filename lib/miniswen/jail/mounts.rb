# frozen_string_literal: true

require "set"

module Miniswen
  class Jail < Local
    module Mounts
      Mount = Data.define(:id, :parent, :device, :root, :target, :options, :type, :fs_options) do
        def self.parse(line)
          fields, filesystem = line.split(" - ", 2)
          id, parent, device, root, target, options = fields.split
          type, _, fs_options = filesystem.split
          new(id, parent, device, unescape(root), unescape(target), options.split(","), type, fs_options.split(","))
        end

        def self.unescape(path) = path.gsub(/\\([0-7]{3})/) { $1.to_i(8).chr }
      end

      def self.protect
        visible = visible_mounts
        procfs = visible.fetch("/proc")
        raise "expected procfs at /proc" unless procfs.type == "proc" && procfs.root == "/"

        visible.each_value do |mount|
          system("mount", "-i", "-o", "remount,bind,ro", "--", mount.target, exception: true) if mount.options.include?("rw")
        end

        # The new procfs scopes PIDs to the jail. Reapply inherited masks before running any tool.
        options = %w[ro nosuid nodev noexec] + procfs.fs_options.grep(/\A(?:hidepid|gid|subset)=/)
        system("mount", "-i", "-t", "proc", "-o", options.join(","), "proc", "/proc", exception: true)
        visible.each_value do |mount|
          path = mount.target
          next unless path.start_with?("/proc/")
          next if mount.device == procfs.device && mount.root == path.delete_prefix("/proc")
          next unless File.exist?(path)

          raise "unexpected procfs symlink: #{path}" unless File.realpath(path) == path
          if File.directory?(path)
            system("mount", "-i", "-t", "tmpfs", "-o", "ro,nosuid,nodev,noexec", "tmpfs", path, exception: true)
          else
            system("mount", "-i", "-o", "bind,ro", "--", "/dev/null", path, exception: true)
          end
        end
      end

      # mountinfo includes covered mounts. At each path, follow only the stack attached to the visible parent.
      def self.visible_mounts
        mounts = File.readlines("/proc/self/mountinfo", mode: "rb").map { Mount.parse(it) }
        ids = mounts.map(&:id).to_set
        visible = {}
        mounts.group_by(&:target).sort.each do |path, layers|
          by_parent = layers.to_h { [ it.parent, it ] }
          if path == "/"
            mount = layers.find { !ids.include?(it.parent) }
          else
            parent = File.dirname(path)
            parent = File.dirname(parent) until parent == "/" || visible.key?(parent)
            mount = by_parent[visible.fetch(parent).id]
          end
          next unless mount

          mount = by_parent.fetch(mount.id) while by_parent.key?(mount.id)
          visible[path] = mount
        end
        visible
      end
    end
  end
end
