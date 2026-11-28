# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require 'pathname'
require_relative 'origin'
require_relative 'archive_member'
require_relative 'license_expression'
require_relative 'license_check'
require_relative 'build_inputs'
require_relative 'build_kind'
require_relative 'import_notices'
require_relative 'dependency_status'
require_relative 'fiasco_parts'
require_relative 'fiasco_toolchain'

module Erx
  # A receipt binds the actual output, the inputs its link loaded and the compiler
  # dependency files.
  # Licenses are derived from those inputs, never asserted by the caller that
  # requests an image. External files require exact reviewed registry entries.
  class PackProvenance
    MAX_METADATA = 64 * 1024 * 1024
    # One input a link loaded, as LLD's --trace names it (lld/ELF/InputFiles.cpp,
    # doParseFile, and toStr): a file as the link names it, or an archive member as
    # archive(member). Printable ASCII without spaces, so every later message and
    # lookup can take the name as it is, and no leading ~, which File.expand_path
    # would read as a home directory.
    LINK_INPUT = /\A(?<file>(?!~)[!-'*-~]+)(?:\((?<member>[!-'*-~]+)\))?\z/
    # One line of a link's input list: the file the link named, relative to the link's
    # directory, and the archive member it took from that file, or nil when the link
    # loaded the file whole.
    LinkInput = Data.define(:file, :member) do
      def to_s = member ? "#{file}(#{member})" : file
    end
    # The statuses of a package of an image: permanent, or package-local for a package of
    # a local test image (LicenseCheck::PACKAGE_LOCAL). A dependency is registered
    # under one of DependencyStatus::ALL.
    PACKAGE_STATUSES = [DependencyStatus::PERMANENT, LicenseCheck::PACKAGE_LOCAL].freeze
    # The example's archive as the image build names it (DoomProgram, ProductionImage);
    # LicenseCheck owns them.
    EXAMPLE_LABEL = LicenseCheck::EXAMPLE_LABEL
    EXAMPLE_ARCHIVE = LicenseCheck::EXAMPLE_ARCHIVE
    EXAMPLE_LICENSES = LicenseCheck::EXAMPLE_LICENSES
    # compiler is the clang that built Fiasco's C17 cores, which Fiasco's audit records.
    def initialize(root:, catalog:, external: [], imports: {}, runner: nil, archive_program: 'llvm-ar', compiler: nil)
      @root = File.realpath(root)
      @compiler = compiler
      raise Error, 'source checking requires a catalog from its trusted builder' unless catalog.is_a?(BuildInputs)
      @catalog = catalog
      @external = {}
      @registered_paths = {}
      # Each license document a record cites, by SHA-256, over every resolve of
      # this resolver: a pack resolves its entries in turn and renders one
      # NOTICES from all of their records.
      @document_texts = {}
      register_external(external)
      @origins = {}
      @runner = runner
      @archive_program = archive_program
      @imports = imports.to_h do |path, status|
        canonical = File.realpath(File.expand_path(path, @root))
        @catalog = @catalog.merge(BuildInputs.imported(root: canonical)) unless @catalog.find_import(canonical)
        [canonical, status]
      end
    end

    # Returns only stable, public names. The caller may include these facts in
    # the manifest check and render NOTICES from the same checked closure.
    def resolve(receipt:, artifact:, build_kind:, notice_budget: MAX_METADATA)
      build_kind = BuildKind.fetch(build_kind)
      unless notice_budget.is_a?(Integer) && notice_budget.positive?
        raise Error, 'invalid provenance notice budget'
      end
      @notice_limit = [notice_budget, MAX_METADATA].min
      @notice_bytes = 0
      @retained_notices = {}
      @metadata = {}
      @origins = {}
      @verified = {}
      @verified_bytes = 0
      @completed_receipts = {}
      records = {}
      seen = {}
      checked = visit(File.expand_path(path_value(receipt), @root), records: records, seen: seen,
                      build_kind: build_kind, depth: 0)
      artifact_path = authorized_path(artifact)
      unless checked.fetch('path') == artifact_path &&
             checked.fetch('sha256') == @catalog.verify(artifact_path).fetch('sha256')
        raise Error, 'receipt is not bound to the requested artifact'
      end
      records.values.sort_by { |record| record.fetch('path').b }.freeze
    rescue KeyError, Errno::ENOENT, Errno::EACCES, Errno::ENOTDIR => error
      raise Error, "invalid build receipt: #{error.message}"
    end

    def artifact_hash(path)
      @catalog.entry(path).fetch('sha256')
    end

    NOTICES_PREAMBLE = <<~TEXT
      erXos image source notices

      Files that carry the same notice are listed together, with their license,
      how it was found, the license documents the notice cites and the files'
      own notice text, which holds their copyright lines. Each cited document
      follows once, after every group, under its name.

    TEXT

    # NOTICES, laid out as a FreeBSD or Debian copyright file is: one group per
    # distinct file notice, naming every file that carries it, then each
    # license document once. A record's own notice is the file's leading
    # comment, so every distinct copyright line appears in its group.
    def notices(records, budget: MAX_METADATA)
      raise Error, 'invalid image notice budget' unless budget.is_a?(Integer) && budget.positive?
      parts = [NOTICES_PREAMBLE.b]
      groups = records.group_by { |record| record.values_at('license', 'evidence', 'notice_documents', 'notice') }
      groups.each do |(license, evidence, cited, notice), members|
        parts << "Files:\n"
        members.each { |record| parts << '  ' << record.fetch('path') << "\n" }
        parts << 'License: ' << license << "\nEvidence: " << evidence << "\n"
        parts << 'Documents: ' << cited.map { |document| document.fetch('path') }.join(', ') << "\n" unless cited.empty?
        parts << notice << "\n" unless notice.empty?
        parts << "\n"
      end
      document_sections(records).each do |names, text|
        parts << 'Document: ' << names.join(', ') << "\n" << text << "\n\n"
      end
      raise Error, 'image notices exceed host budget' if parts.sum(&:bytesize) > budget
      # Path labels are UTF-8 and notice bytes binary: join them as bytes.
      parts.map(&:b).join.freeze
    end

    # Each document the records cite, once: the names it is cited under and its
    # checked text, ordered by those names.
    def document_sections(records)
      named = records.flat_map { |record| record.fetch('notice_documents') }.uniq
                     .group_by { |document| document.fetch('sha256') }
      named.map do |digest, documents|
        names = documents.map { |document| document.fetch('path').b }.sort
        text = @document_texts.fetch(digest) { raise Error, "notice cites a document this resolver did not read: #{names.first}" }
        [names, digest, text]
      end.sort_by { |names, digest, _text| [names, digest] }.map { |names, _digest, text| [names, text] }
    end

    # Make dependency syntax has escaped whitespace and continued lines. It is
    # not shell syntax; no command, variable or wildcard expansion takes place.
    def self.dependencies(bytes)
      raise Error, 'dependency file is too large' if bytes.bytesize > MAX_METADATA
      rules = bytes.gsub(/\\\r?\n/, '').lines.reject { |line| line.strip.empty? }
      raise Error, 'dependency file has no rule' if rules.empty?
      targets, sources = dependency_rule(rules.first)
      raise Error, 'dependency rule has no sources' if sources.empty?
      rules.drop(1).each do |line|
        phony_targets, phony_sources = dependency_rule(line)
        unless phony_sources.empty? && phony_targets.all? { |target| sources.include?(target) }
          raise Error, 'unsupported compiler phony dependency rule'
        end
      end
      [targets, sources].freeze
    end

    def self.dependency_rule(text)
      words = []
      token = ''.b
      escaped = false
      target_end = nil
      text.each_byte do |byte|
        if escaped
          token << byte
          escaped = false
        elsif byte == 92
          escaped = true
        elsif byte == 58 && target_end.nil?
          words << token unless token.empty?
          token = ''.b
          target_end = words.size
        elsif [9, 10, 13, 32].include?(byte)
          words << token unless token.empty?
          token = ''.b
        elsif byte == 0 || byte == 36 || byte == 35 || byte == 58
          raise Error, 'unsupported dependency syntax'
        else
          token << byte
        end
      end
      raise Error, 'unterminated dependency escape' if escaped
      words << token unless token.empty?
      unless target_end && target_end.positive?
        raise Error, 'dependency rule has no target'
      end
      [words.take(target_end).freeze, words.drop(target_end).uniq.freeze].freeze
    end
    private_class_method :dependency_rule

    # The inputs a link loaded, from the list LLD's --trace prints: one line per
    # object, shared object or archive member, as LLD reads it and before it
    # merges, folds or discards a section, so an input whose only bytes in the
    # output sit in a section LLD made (merged strings and constants) is named
    # as every other is. A loaded input whose bytes all went counts as well,
    # which only widens the audit. A receipt or audit names only a list from a
    # link that succeeded: Fiasco's make rules give the list its name only after
    # the link exits cleanly, and NativeRoot raises before it writes the receipt.
    # A list that does not end with a newline (cut short, or empty) or has a line
    # that is not one input name is refused.
    def self.link_inputs(bytes)
      raise Error, 'link input list is too large' if bytes.bytesize > MAX_METADATA
      list = bytes.b
      raise Error, 'link input list does not end with a newline' unless list.end_with?("\n")
      list.lines(chomp: true).uniq.map do |line|
        parts = LINK_INPUT.match(line)
        raise Error, 'link input list has a line that is not an input name' unless parts
        LinkInput.new(file: parts[:file], member: parts[:member])
      end.freeze
    end

    private

    def visit(path, records:, seen:, build_kind:, depth:, expected: nil)
      raise Error, 'receipt graph exceeds its depth bound' if depth >= 16
      path = authorized_path(path, expected: expected)
      raise Error, 'cyclic build receipt' if seen[path]
      return @completed_receipts.fetch(path) if @completed_receipts.key?(path)
      seen[path] = true
      bytes = snapshot_bytes(path, expected: expected)
      receipt = JsonInput.parse(bytes, max_bytes: MAX_METADATA, label: 'build receipt')
      raise Error, 'unsupported build receipt version' unless receipt.is_a?(Hash) && receipt['version'] == 1
      if receipt['kind'] == 'fiasco'
        exact_keys(receipt, %w[version kind artifact audit])
        fixed_fiasco_path(receipt.fetch('artifact'), 'images/bootstrap.raw')
        fixed_fiasco_path(receipt.fetch('audit'), 'provenance.json')
      end
      output = checked_file(receipt.fetch('artifact'))
      case receipt.fetch('kind')
      when 'assembled'
        exact_keys(receipt, %w[version kind artifact components producer])
        attribute(checked_file(receipt.fetch('producer')).fetch('path'), records, build_kind)
        components = receipt.fetch('components')
        raise Error, 'assembled receipt has no components' unless components.is_a?(Array) && components.size.between?(1, 64)
        components.each do |component|
          file = checked_file(component)
          visit(file.fetch('path'), records: records, seen: seen,
                build_kind: build_kind, depth: depth + 1, expected: file.fetch('sha256'))
        end
      when 'linked'
        exact_keys(receipt, %w[version kind artifact linker_inputs compiles archives inputs])
        resolve_link(receipt, records: records, build_kind: build_kind)
      when 'fiasco'
        resolve_fiasco(receipt, records: records, build_kind: build_kind)
      when 'compiled'
        # A file with no link to read: Erlang's, or one the build generates, such as the
        # build facts, whose sources are the code that writes it. This attributes licenses
        # to the sources it names and proves nothing about what the file was made from.
        exact_keys(receipt, %w[version kind artifact sources])
        sources = receipt.fetch('sources')
        raise Error, 'compiled receipt has no sources' unless sources.is_a?(Array) && sources.size.between?(1, 64)
        sources.each { |source| attribute(checked_file(source).fetch('path'), records, build_kind) }
      when 'package'
        # An app's package an image takes as it is (ImageApps), from outside the tree: it
        # is attributed whole, as an archive is, under the license its header declares.
        # Its external registration states it as permanent, so a package whose license is
        # absent or not permissive enters no image, or as package-local, which only a
        # local test image's build registers (ImageApps::Plan#status) and only a
        # development build accepts under a license that is not permissive.
        exact_keys(receipt, %w[version kind artifact])
        package = output.fetch('path')
        registered = @external[package]
        raise Error, 'a package receipt names a package registered as neither permanent nor package-local' unless
          PACKAGE_STATUSES.include?(registered&.fetch('status'))

        begin
          attribute(package, records, build_kind, statuses: PACKAGE_STATUSES)
        rescue Error => error
          raise Error, "the package #{registered.fetch('label')} cannot enter the image: #{error.message}; " \
                       'only a local test image (tools/erx pack --local) takes a package whose license is not permissive'
        end
      else
        raise Error, 'unknown build receipt kind'
      end
      seen.delete(path)
      @completed_receipts[path] = output.freeze
    end

    def fixed_fiasco_path(reference, relative)
      exact_keys(reference, %w[path sha256])
      expected = File.join(@root, 'build/fiasco', relative)
      declared = File.expand_path(path_value(reference.fetch('path')), @root)
      unless declared == expected && File.realpath(declared) == expected
        raise Error, 'Fiasco receipts require the fixed backend artifact and audit paths'
      end
    end

    def resolve_fiasco(receipt, records:, build_kind:)
      raise Error, 'Fiasco provenance requires a command runner' unless @runner
      require_relative 'fiasco_provenance'
      expected = verified_read(receipt.fetch('audit'))
      external, fresh, catalog = fresh_fiasco_audit
      raise Error, 'Fiasco auditor did not supply its checked input catalog' unless catalog.is_a?(BuildInputs)
      @catalog = @catalog.merge(catalog)
      unless fresh.fetch('state') == 'complete' && FiascoProvenance.canonical_report(fresh) == expected
        raise Error, 'Fiasco build record is stale or incomplete'
      end
      image = fresh.fetch('image').fetch('artifact')
      unless File.expand_path(image.fetch('path'), @root) == File.expand_path(receipt.fetch('artifact').fetch('path'), @root) &&
             image.fetch('sha256') == receipt.fetch('artifact').fetch('sha256')
        raise Error, 'Fiasco audit does not bind the checked final image'
      end
      register_external(external)
      FiascoParts::STATUSES.each do |part, status|
        [File.join(@root, 'fiasco', part), File.join(@root, FiascoParts::INPUTS, part)].each do |directory|
          @imports[directory] = status if File.directory?(directory) && @catalog.find_import(directory)
        end
      end
      fresh.fetch('sources').each do |source|
        next unless source.key?('license')
        path = source.fetch('source', source.fetch('path'))
        # Only the grants matter here, for the notices; attribute runs the license check.
        selected = LicenseExpression.select(source.fetch('license'), allow_restricted: true)
        notices = source.fetch('notices', []) + selected.fetch('grants').flat_map do |grant|
          fresh.fetch('license_notices', {}).fetch(grant, [])
        end
        # A file erXos added to the fork is in no import's inventory, nor is a core's copy
        # under Fiasco's inputs, so the audit's finding is their attribution. An addition
        # takes erXos's own license for its notice.
        addition = source['evidence'].to_s.start_with?('erXos addition')
        notices += [{ 'path' => 'LICENSE', 'sha256' => @catalog.entry(File.join(@root, 'LICENSE')).fetch('sha256') }] if addition
        attribute(File.expand_path(path, @root), records, build_kind, additional_notices: notices,
                  public_path: source['original_source'], audited: source)
      end
    end

    def fresh_fiasco_audit
      # One audit answers every receipt of this resolver: it reads the whole of Fiasco's
      # build, and an image names that build once per entry and again at its snapshot.
      @fiasco_audit ||= begin
        toolchain = FiascoToolchain.new(compiler: @compiler.to_s, linker: ENV.fetch('ERX_LLD', ''))
        external = FiascoProvenance.llvm_registry(root: @root, compiler: @compiler, runner: @runner)
        auditor = FiascoProvenance.new(root: @root, runner: @runner, kind: BuildKind::DEVELOPMENT, external: external,
                                        toolchain: toolchain)
        fresh = auditor.audit
        # The build's own gate, again: a receipt an earlier build wrote vouches only
        # for a closure the gate passes now. resolve_fiasco refuses an incomplete one.
        auditor.check_permissive(fresh) if fresh.fetch('state') == 'complete'
        [external, fresh, auditor.input_catalog].freeze
      end
    end

    def resolve_link(receipt, records:, build_kind:)
      loaded = receipt.fetch('linker_inputs')
      exact_keys(loaded, %w[path sha256 directory])
      directory = File.expand_path(path_value(loaded.fetch('directory')), @root)
      contributors = self.class.link_inputs(verified_read(loaded.reject { |key, _| key == 'directory' }))
      compiles = receipt.fetch('compiles')
      archives = receipt.fetch('archives')
      inputs = receipt.fetch('inputs')
      unless compiles.is_a?(Array) && archives.is_a?(Array) && inputs.is_a?(Array) &&
             compiles.size + archives.size + inputs.size <= 65_536
        raise Error, 'invalid receipt input lists'
      end
      objects = compiles.to_h do |compile|
        exact_keys(compile, %w[object dependency directory sources])
        object = checked_file(compile.fetch('object'))
        cwd = File.expand_path(path_value(compile.fetch('directory')), @root)
        targets, sources = self.class.dependencies(verified_read(compile.fetch('dependency')))
        unless targets.any? { |target| File.expand_path(target, cwd) == object.fetch('path') }
          raise Error, 'dependency target does not name its compiled object'
        end
        derived = sources.map { |source| authorized_path(File.expand_path(source, cwd)) }.uniq.sort
        source_inventory = compile.fetch('sources')
        unless source_inventory.is_a?(Array) && source_inventory.size.between?(1, 65_536)
          raise Error, 'invalid compiled source inventory'
        end
        declared = source_inventory.map { |source| checked_file(source).fetch('path') }.uniq.sort
        raise Error, 'compiled source inventory disagrees with dependencies' unless derived == declared
        [object.fetch('path'), derived]
      end
      raise Error, 'duplicate object receipt' unless objects.size == compiles.size
      archive_members = archives.each_with_object({}) do |archive, selected|
        exact_keys(archive, %w[path sha256 members])
        file = checked_file(archive.reject { |key, _| key == 'members' })
        members = archive.fetch('members')
        raise Error, 'invalid archive member inventory' unless members.is_a?(Array) && members.size.between?(1, 65_536)
        members.each do |member|
          exact_keys(member, %w[name sha256 object_path])
          object = checked_file('path' => member.fetch('object_path'), 'sha256' => member.fetch('sha256'))
          unless objects.key?(object.fetch('path')) && member.fetch('name').is_a?(String) &&
                 !member.fetch('name').match?(/[\s()\/]/)
            raise Error, 'archive member has no compiled input receipt'
          end
          name = "#{file.fetch('path')}(#{member.fetch('name')})"
          raise Error, 'duplicate archive member receipt' if selected.key?(name)
          raise Error, 'archive verification requires a command runner' unless @runner
          extracted_hash = ArchiveMember.sha256(bytes: verified_read(file), member: member.fetch('name'),
            runner: @runner, program: @archive_program, directory: File.join(@root, 'build'), owner_root: @root, name: 'archive-member')
          unless extracted_hash == object.fetch('sha256')
            raise Error, 'archive member differs from its compiled object'
          end
          selected[name] = object.fetch('path')
        end
      end
      contributors.each do |contributor|
        if contributor.member
          archive = File.expand_path(contributor.file, directory)
          object = archive_members["#{archive}(#{contributor.member})"]
          unless object
            # A registered archive is keyed by its real path; a link names it as the search path does.
            archive_path = File.realpath(archive)
            if @external.key?(archive_path)
              attribute(archive_path, records, build_kind)
              next
            end
          end
          raise Error, "unresolved archive contribution: #{contributor}" unless object
        else
          object = File.expand_path(contributor.file, directory)
        end
        sources = objects[object]
        if sources
          sources.each { |source| attribute(source, records, build_kind) }
        elsif @external.key?(object)
          attribute(object, records, build_kind)
        else
          raise Error, "unresolved linked object: #{object}"
        end
      end
      inputs.each { |input| attribute(checked_file(input).fetch('path'), records, build_kind) }
    end

    # statuses are those path's registration may state: a dependency's, or a package's
    # for the package receipt alone, so no other input is ever accepted as package-local.
    def attribute(path, records, build_kind, additional_notices: [], public_path: nil, audited: nil,
                  statuses: DependencyStatus::ALL)
      path = authorized_path(path)
      document_references = additional_notices.map { |notice| notice_document(notice) }
      if records.key?(path)
        existing = records.fetch(path)
        cited = (existing.fetch('notice_documents') + document_references).uniq
        records[path] = existing.merge('notice_documents' => cited.freeze).freeze unless cited == existing.fetch('notice_documents')
        return
      end
      if @external.key?(path)
        checked_file('path' => path, 'sha256' => @external.fetch(path).fetch('sha256'))
      end
      bytes = snapshot_bytes(path, expected: @verified[path])
      hash = Digest::SHA256.hexdigest(bytes)
      if @verified.key?(path) && @verified.fetch(path) != hash
        raise Error, "provenance source changed while its provenance was checked: #{path}"
      end
      font_data = false
      if @external.key?(path)
        external = @external.fetch(path)
        raise Error, "changed external provenance input: #{path}" unless external.fetch('sha256') == hash
        license = external.fetch('license')
        font_data = external.fetch('font_data', false)
        label = external.fetch('label')
        evidence = external.fetch('evidence')
        status = external.fetch('status')
        # An external input is a binary or an archive: its notices are documents alone.
        own_notice = ''.b
        document_references.concat(external.fetch('notices').map { |item| notice_document(item) })
      elsif path.start_with?(@root + '/')
        label = path.delete_prefix(@root + '/')
        origin_root = find_origin(File.dirname(path))
        status = if origin_root
                   @imports.fetch(origin_root) { audited ? DependencyStatus::PERMANENT : raise(Error, "unregistered imported dependency: #{label}") }
                 else
                   DependencyStatus::PERMANENT
                 end
        item = origin_root && imported_item(origin_root, path, bytes: bytes, label: label, audited: audited)
        if item
          license = item.fetch('license')
          evidence = item.fetch('evidence')
          own_notice = leading_notice(bytes)
        else
          # Build outputs have no stable staging directory. Content identifies
          # a generated source while preserving its readable file name.
          label = "build/generated/#{hash}/#{File.basename(path)}" if label.start_with?('build/')
          # A file outside every import tree, or erXos's own addition inside
          # one, is erXos's or generated, and states its license by its SPDX
          # line (Attribution.for_own_file).
          attribution = Attribution.for_own_file(bytes: bytes)
          license = attribution.fetch('license')
          evidence = attribution.fetch('evidence')
          license_document = File.join(@root, 'LICENSE')
          own_notice = leading_notice(bytes)
          document_references << notice_document('path' => license_document,
            'sha256' => @catalog.entry(license_document).fetch('sha256'))
        end
      else
        raise Error, "unresolved external provenance input: #{path}"
      end
      Attribution.validate_expression(license)
      raise Error, 'invalid font data statement' unless [true, false].include?(font_data)
      raise Error, 'invalid dependency provenance status' unless statuses.include?(status)
      if public_path
        unless public_path.is_a?(String) && !public_path.start_with?('/') &&
               public_path.split('/', -1).none? { |part| ['', '.', '..'].include?(part) }
          raise Error, 'invalid public source label'
        end
        label = public_path
      end
      raise Error, 'invalid public provenance label' unless public_label?(label)
      read_from = path.delete_prefix(@root + '/')
      # The example's archive is an external registration, never an import's file, so no
      # other input can take the example status.
      example_archive = @external.key?(path) && LicenseCheck.example?(label:, license:, path: read_from)
      if status == DependencyStatus::EXAMPLE && !example_archive
        raise Error, "#{label} (#{license}) cannot be registered as example: only #{EXAMPLE_LABEL} under " \
                     "#{EXAMPLE_LICENSES.join(' or ')}, at #{EXAMPLE_ARCHIVE}, is"
      end
      selected = LicenseCheck.select(license, status:, label:, path: read_from, build_kind:, font_data:)
      if item
        profile_path = File.join(@root, ImportNotices::PROFILE)
        references = if @catalog.include_path?(profile_path)
                       profile = @notice_profile ||= ImportNotices.parse(snapshot_bytes(profile_path))
                       ImportNotices.select(profile, source: label, grants: selected.fetch('grants'))
                     else
                       []
                     end
        raise Error, "selected import grant of #{label} (#{license}) has no checked notice document" if references.empty? && additional_notices.empty?
        document_references.concat(references.map { |reference| notice_document(reference) })
      end
      notice = retain_notice(own_notice)
      records[path] = { 'path' => label.freeze, 'sha256' => hash.freeze,
                        'license' => selected.fetch('license'), 'declared_license' => license.freeze,
                        'evidence' => evidence.freeze,
                        'status' => status.freeze, 'notice' => notice.freeze,
                        'notice_documents' => document_references.uniq.freeze }.freeze
    end

    # The inventory row of a file in an import. nil for a file erXos added to the
    # tree: its own header is its attribution, so it takes the license and
    # notices of erXos's other code, not the import's, and the status of the
    # tree it lives in. A catalog may hold a file captured after the tree's
    # check, so the notice is read here from the hashed bytes; a file with
    # neither row nor notice has no license to record.
    def imported_item(origin_root, path, bytes:, label:, audited:)
      inventory = @catalog.find_import(origin_root)
      raise Error, 'import source is absent from its checked catalog' unless inventory || audited
      relative = path.delete_prefix(origin_root + '/')
      item = (inventory && (inventory.fetch('changes')[relative] || inventory.fetch('files')[relative])) || audited
      raise Error, "unresolved imported input: #{label}" unless item || Attribution.erxos_addition?(bytes)
      item
    end

    # Reads a license document a record cites, checked against its hash, and
    # keeps its text once for NOTICES; returns the record's reference.
    def notice_document(reference)
      text = verified_read(reference, maximum: @notice_limit)
      cited = notice_reference(reference)
      @document_texts[cited.fetch('sha256')] ||= retain_notice(text)
      cited
    end

    def notice_reference(reference)
      canonical = authorized_path(reference.fetch('path'), expected: reference.fetch('sha256'))
      label = if canonical.start_with?(@root + '/')
                canonical.delete_prefix(@root + '/')
              else
                "external-notice/#{reference.fetch('sha256')}/#{File.basename(canonical)}"
              end
      raise Error, 'invalid notice document label' unless public_label?(label)
      { 'path' => label.freeze, 'sha256' => reference.fetch('sha256').dup.freeze }.freeze
    end

    # A name NOTICES prints on a line of its own: relative, UTF-8, no controls.
    def public_label?(label)
      label.is_a?(String) && !label.start_with?('/') && label.valid_encoding? && !label.match?(/[\x00-\x1f\x7f]/)
    end

    # The import root that holds directory, or nil for erXos's own code: the
    # nearest directory with an ORIGIN.md, or a submodule (Origin::SUBMODULES).
    # A submodule's ORIGIN.md sits beside it, in a directory that is no import
    # root, so the files erXos keeps there are its own.
    def find_origin(directory)
      while directory.start_with?(@root + '/') || directory == @root
        relative = directory.delete_prefix(@root).delete_prefix('/')
        return directory if Origin::SUBMODULES.include?(relative)
        return directory if File.file?(File.join(directory, 'ORIGIN.md')) && !holds_submodule?(relative)
        break if directory == @root
        directory = File.dirname(directory)
      end
      nil
    end

    def holds_submodule?(relative) = Origin::SUBMODULES.any? { |submodule| File.dirname(submodule) == relative }

    def checked_file(reference)
      exact_keys(reference, %w[path sha256])
      expected = reference.fetch('sha256')
      unless expected.is_a?(String) && expected.match?(/\A[0-9a-f]{64}\z/)
        raise Error, 'invalid receipt SHA-256'
      end
      path = authorized_path(reference.fetch('path'), expected: expected)
      if @verified.key?(path)
        raise Error, "conflicting receipt input hash: #{path}" unless @verified.fetch(path) == expected
        return { 'path' => path, 'sha256' => expected }.freeze
      end
      @verified_bytes += @catalog.entry(path).fetch('size')
      raise Error, 'provenance input closure exceeds host budget' if @verified_bytes > 1024 * 1024 * 1024
      @catalog.verify(path)
      @verified[path] = expected
      { 'path' => path, 'sha256' => expected }.freeze
    end

    # Every parser/rendering consumer gets this immutable snapshot, whose own
    # bytes satisfy the expected digest. A pathname check followed by a separate
    # read cannot establish that property when an input is replaced.
    def verified_read(reference, maximum: MAX_METADATA)
      file = checked_file(reference)
      snapshot_bytes(file.fetch('path'), expected: file.fetch('sha256'), maximum: maximum)
    end

    def snapshot_bytes(path, expected: nil, maximum: MAX_METADATA)
      path = authorized_path(path, expected: expected)
      expected ||= @registered_paths[path]
      bytes = @metadata[path] ||= bounded_read(path, maximum: maximum).freeze
      raise Error, 'receipt metadata exceeds its bound' if bytes.bytesize > maximum
      if expected && Digest::SHA256.hexdigest(bytes) != expected
        raise Error, "consumed provenance bytes differ from their hash: #{path}"
      end
      bytes
    end

    def bounded_read(path, maximum: MAX_METADATA)
      path = authorized_path(path)
      @catalog.read(path, maximum: maximum)
    end

    def retain_notice(text)
      size = text.bytesize
      raise Error, 'provenance notice exceeds host budget' if size > @notice_limit
      digest = Digest::SHA256.hexdigest(text)
      return @retained_notices.fetch(digest) if @retained_notices.key?(digest)
      raise Error, 'provenance notices exceed host budget' if size > @notice_limit - @notice_bytes
      @notice_bytes += size
      @retained_notices[digest] = text.b.freeze
    end

    def exact_keys(value, fields)
      unless value.is_a?(Hash) && value.keys.sort == fields.sort
        raise Error, 'invalid receipt fields'
      end
    end

    def path_value(value)
      unless value.is_a?(String) && value.bytesize.between?(1, 4096) && !value.include?("\0")
        raise Error, 'invalid receipt filesystem path'
      end
      value
    end

    # Receipt fields describe inputs; they never grant access to new roots.
    # Resolve links before opening or hashing, then use only this canonical path.
    def authorized_path(value, expected: nil)
      canonical = @catalog.authorize(File.expand_path(path_value(value), @root), expected: expected)
      if expected && @registered_paths.key?(canonical) && @registered_paths.fetch(canonical) != expected
        raise Error, 'external build record hash differs from its registration'
      end
      canonical
    end

    def register_external(entries)
      entries.each do |entry|
        canonical = File.realpath(entry.fetch('path'))
        if @external.key?(canonical) && @external.fetch(canonical) != entry
          raise Error, 'duplicate or conflicting external source registration'
        end
        @external[canonical] = entry
        [entry, *entry.fetch('notices')].each do |file|
          path = File.realpath(File.expand_path(path_value(file.fetch('path')), @root))
          hash = file.fetch('sha256')
          unless hash.is_a?(String) && hash.match?(/\A[0-9a-f]{64}\z/) &&
                 (!@registered_paths.key?(path) || @registered_paths.fetch(path) == hash)
            raise Error, 'invalid or conflicting external file registration'
          end
          @registered_paths[path] = hash
        end
      end
      paths = entries.flat_map { |entry| [entry.fetch('path'), *entry.fetch('notices').map { |notice| notice.fetch('path') }] }
      @catalog = @catalog.merge(BuildInputs.capture(root: @root, paths: paths)) unless paths.empty?
      paths.each do |path|
        canonical = File.realpath(File.expand_path(path, @root))
        unless @catalog.entry(canonical).fetch('sha256') == @registered_paths.fetch(canonical)
          raise Error, 'external source differs from its registration'
        end
      end
    end

    def leading_notice(bytes)
      block = false
      bytes.lines.take_while do |line|
        stripped = line.lstrip
        if block
          block = !stripped.include?('*/')
          true
        elsif stripped.start_with?('/*')
          block = !stripped.include?('*/')
          true
        else
          stripped.strip.empty? || stripped.start_with?('//', '#', '%', '--', ';')
        end
      end.join
    end
  end
end
