# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'
require 'zlib'
require_relative 'line_escape'

module Erx
  # A second opinion on a FAT volume erXos wrote, beside fsimg's verify: the host's own
  # BSD checker, macOS's fsck_msdos or FreeBSD's fsck_msdosfs, run with -n, which opens
  # the volume read-only and repairs nothing. docs/design-storage.md ("Removable media:
  # FAT"): the harnesses report what it finds and fail nothing, and a volume it finds
  # fault with stays for reading. A host with neither checker gives no opinion, and says
  # so.
  module FatSecondOpinion
    CHECKERS = %w[/sbin/fsck_msdos /sbin/fsck_msdosfs].freeze
    # A checker that runs this long is stopped; a volume of the tests' size takes
    # milliseconds.
    DEADLINE = 60
    # gtimeout's statuses for a command it stopped, by SIGTERM and by SIGKILL.
    TIMED_OUT = [124, 137].freeze
    # The checker's closing count, which both print whatever they find: "N files, SIZE
    # free (N clusters)", macOS's as a warning.
    COUNT = /\A(?:Warning: )?\d+ files?, .* free \(\d+ clusters?\)\z/
    # macOS's checker's warning that FAT32's FSInfo free count is unset, with its declined
    # question. The FAT specification (Microsoft's FAT32 File System Specification 1.03,
    # FSI_Free_Count) gives 0xFFFFFFFF as "unknown and must be computed", and the FAT
    # server writes it so (erx_fat_alloc's dirty/1), so the report counts it apart.
    UNSET_FREE_COUNT = /^Warning: Free space in FSInfo block is unset \(should be \d+\)\nFix\?\n: no\n/
    UNAVAILABLE = 'no BSD FAT checker on this host (fsck_msdos, fsck_msdosfs): no second opinion'

    # The checker's answer on one volume: its exit status, nil when it did not finish or
    # the volume could not be given to it, and what it printed, or why.
    Verdict = Data.define(:checker, :status, :output) do
      # The lines that say something about the volume: all but blank lines, the phase
      # headings ("** "), the closing count and an unset free count. Both checkers under
      # -n decline each repair ("Fix? no") and may still exit 0, so the status alone is
      # not the verdict.
      def findings
        output.b.gsub(UNSET_FREE_COUNT, '').lines.map(&:strip)
              .reject { |line| line.empty? || line.start_with?('** ') || line.match?(COUNT) }
      end

      def unset_free_count? = output.b.match?(UNSET_FREE_COUNT)
      def clean? = status == 0 && findings.empty?

      # One line for a report. The checker's lines may hold the volume's names, and the
      # volume may be a guest's, so each is escaped.
      def summary
        return "#{File.basename(checker)} -n finds nothing" if clean?

        outcome = status.nil? ? 'did not finish' : "exits #{status}"
        "#{File.basename(checker)} -n #{outcome}: #{findings.map { |line| LineEscape.escape(line) }.join('; ')}"
      end
    end

    module_function

    # The checker this host has, or nil.
    def checker = CHECKERS.find { |path| File.executable?(path) }

    # The checker's verdict on the volume file at path, or nil on a host with none.
    def check(path)
      found = checker
      return nil if found.nil?

      output, status = Open3.capture2e('gtimeout', '-k', '10', DEADLINE.to_s, found, '-n', path, stdin_data: '',
                                       binmode: true)
      return Verdict.new(checker: found, status: status.exitstatus, output: output) unless TIMED_OUT.include?(status.exitstatus)

      Verdict.new(checker: found, status: nil, output: "stopped after #{DEADLINE} s\n#{output}")
    end

    # The environment under which erx_fat_alloc_tests:verify/1 keeps each volume fsimg
    # verifies in directory, emptied here, as MD5.img.gz, for report/1.
    def environment(directory)
      FileUtils.rm_rf(directory)
      FileUtils.mkdir_p(directory)
      { 'ERX_FAT_KEEP' => directory }
    end

    # The checker's report on the volumes kept in directory: a line counting them and
    # those it finds fault with, then a line for each of those, naming its compressed
    # copy. The compressed copies all stay, for reading and for another host's checker.
    def report(directory)
      kept = Dir.glob('*.img.gz', base: directory).sort.map { |name| File.join(directory, name) }
      found = checker
      return ["#{kept.size} volumes kept in #{directory}; #{UNAVAILABLE}"] if found.nil?

      verdicts = kept.to_h { |path| [path, opinion(path)] }
      flagged = verdicts.reject { |_, verdict| verdict.clean? }
      ["#{File.basename(found)} -n: #{kept.size} volumes kept in #{directory}, #{flagged.size} with findings, " \
       "#{verdicts.values.count(&:unset_free_count?)} with an unset FSInfo free count, which the specification permits",
       *flagged.map { |volume, verdict| "#{volume}: #{verdict.summary}" }]
    end

    # The verdict on the compressed volume at path, inflated into a directory of its own
    # for the check; a copy that does not inflate is a verdict that says so.
    def opinion(path)
      Dir.mktmpdir('erx-fat-second-opinion') do |work|
        volume = File.join(work, 'volume.img')
        Zlib::GzipReader.open(path) { |inflated| File.open(volume, 'wb') { |file| IO.copy_stream(inflated, file) } }
        check(volume)
      end
    rescue Zlib::Error, SystemCallError => e
      Verdict.new(checker: checker, status: nil, output: "the kept volume does not inflate: #{e.message}\n")
    end
    private_class_method :opinion
  end
end
