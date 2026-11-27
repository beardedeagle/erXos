# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'digest'
require_relative 'error'
require_relative 'abi'
require_relative 'bounded_file'
require_relative 'generation_plan'

module Erx
  # The USB mass-storage quirk table (docs/design-usb.md, "Device quirks"): the file
  # abi/formats/usb_quirks.txt, read and checked whole, becomes the generated Erlang
  # module erx_usb_quirks, whose lookup/3 the claim table calls with a device's vendor,
  # product and bcdDevice, and whose has/2 every consumer asks whether a device has a
  # kind. A row's kinds are members of the enum usb_quirk of abi/formats/usb.txt, so a
  # row can name only a behaviour the stack has, and has/2's contract takes only those
  # members, so Dialyzer refuses a consumer that names another; its citations name only
  # a source the file declares, in the form its origin fixes. The file's own header
  # states its grammar.
  module UsbQuirks
    class TableError < Error; end

    TABLE = 'abi/formats/usb_quirks.txt'
    OUTPUT = 'erlang/apps/erx_usb/src/erx_usb_quirks.erl'
    GENERATOR = 'tools/lib/erx/usb_quirks.rb'
    MAX_TABLE_BYTES = 262_144
    KIND_ENUM = 'usb_quirk'
    NAME = /\A[a-z][a-z0-9_]{0,31}\z/
    ID = /\A(\h{4}):(\h{4}|\*)\z/
    RANGE = /\A(\h{4})-(\h{4})\z/
    CITE = /\A([a-z][a-z0-9_]{0,31})(?::([1-9][0-9]{0,6}))?\z/
    # A source's pin: the commit its release names, or the SHA-256 of the archive it was
    # released as.
    PIN = /\A(?:\h{12,40}|\h{64})\z/
    # A notice's lines are the comment lines after its `notice NAME` line that are indented
    # by three spaces or empty, so the header's own prose, which is not, ends the notice.
    NOTICE_BODY = /\A#(?: {3}.*)?\z/
    # Dialyzer widens a union of more atoms than this to atom() (erl_types.erl, SET_LIMIT),
    # and has/2's contract would then refuse no kind.
    MAX_KINDS = 13
    ERXOS_COPYRIGHT = 'Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>'

    # One row: vendor, product (nil for every product of the vendor), the inclusive
    # bcdDevice range, its kinds as the enum's members and its citations as written.
    Row = Data.define(:vendor, :product, :low, :high, :kinds, :cites) do
      # Rows sort by vendor, then a vendor's every-product row first, then range.
      def key = [vendor, product ? product + 1 : 0, low, high]
    end

    # What a source is to erXos, which fixes how its rows cite it. Code: a BSD source whose
    # rows derive from its code, cited by line and reproduced under a notice whose SHA-256
    # is pinned here. Facts: a record of identifiers written in its own words, or erXos's own
    # measurement record, cited by name alone and carrying no notice. A source this list does not name is refused, and naming
    # one is a decision about its license: a copyleft source is never code.
    Origin = Data.define(:kind, :notice_sha256) do
      def code? = kind == :code
    end

    ORIGINS = {
      'freebsd' => Origin.new(kind: :code, notice_sha256: '9e59d19124983b0f5c48e8b8f63d11b602641949ed458480977aa059f05b0dbf'),
      'netbsd' => Origin.new(kind: :code, notice_sha256: '1d9bdf569aa392fc7063d41a86793d560d7f27b0cb8f7ecf27673b2ec3dff69d'),
      'openbsd' => Origin.new(kind: :code, notice_sha256: '4e407fbb3cb4e8a588a568043d4d858e4f6fcefac0c5e65c971d97f726a70153'),
      'linux' => Origin.new(kind: :facts, notice_sha256: nil),
      'erxos' => Origin.new(kind: :facts, notice_sha256: nil)
    }.freeze

    # A declared source: its origin, and the release and pin its rows were read at.
    Source = Data.define(:origin, :release, :pin)

    # The table: its rows, its sources by name in declaration order, and the notice lines of
    # each source whose origin is code, by name.
    Table = Data.define(:rows, :sources, :notices)

    module_function

    # The plan Erx::Generated publishes into the build tree. It reads the table and every
    # ABI source, which the enum of kinds comes from.
    def generation(root:)
      root = File.realpath(root)
      sources = ABI::Sources.read(root: root)
      kinds = kinds(ABI::Model.validate(sources))
      text = BoundedFile.read(File.join(root, TABLE), maximum: MAX_TABLE_BYTES)
      table = parse(text: text, kinds: kinds)
      reads = sources.inputs.merge(TABLE => text).transform_values { |bytes| Digest::SHA256.hexdigest(bytes) }
      GenerationPlan.new(files: { OUTPUT => erlang(table, kinds).freeze }, reads: reads)
    end

    # The enum's members in the order of their values.
    def kinds(schema)
      type = schema.types[KIND_ENUM]
      raise TableError, "the ABI declares no enum #{KIND_ENUM}" unless type.is_a?(ABI::EnumType) && !type.flags

      raise TableError, "the enum #{KIND_ENUM} has more than #{MAX_KINDS} members" if type.members.size > MAX_KINDS

      type.members.sort_by { |_member, value| value }.map(&:first).freeze
    end

    # Every source whose origin is code has its notice, and that notice is the exact text its
    # origin pins; no other name has one: a facts source has none, and a notice names a
    # declared source.
    def check_notices(sources:, notices:)
      sources.each do |name, source|
        next unless source.origin.code?

        lines = notices.fetch(name) { raise TableError, "#{TABLE}: source #{name} derives from code and has no notice #{name}" }
        verify_notice(name, lines, source.origin)
      end
      notices.each_key do |name|
        source = sources[name]
        raise TableError, "#{TABLE}: notice #{name} names no declared source" unless source
        raise TableError, "#{TABLE}: notice #{name} is for a facts source, which carries no notice" unless source.origin.code?
      end
    end
    private_class_method :check_notices

    # The notice, as the generated module reproduces it, hashes to what its origin pins.
    def verify_notice(name, lines, origin)
      digest = Digest::SHA256.hexdigest(lines.map { |line| "#{line}\n" }.join)
      return if digest == origin.notice_sha256

      raise TableError, "#{TABLE}: notice #{name} is not #{name}'s license notice (its SHA-256 is #{digest})"
    end
    private_class_method :verify_notice

    # The origin the list of known sources gives a name.
    def origin(name, where:)
      ORIGINS.fetch(name) { raise TableError, "#{where}: #{name} is not a known source (#{ORIGINS.keys.join(', ')})" }
    end
    private_class_method :origin

    # The table of the text, or a TableError naming the line and what is wrong there. The
    # notices are read in the same pass: a notice is the lines after its `notice NAME` line
    # that match NOTICE_BODY, without the comment leader and without the empty lines that end
    # it, which the generated module reproduces after erXos's own.
    def parse(text:, kinds:)
      sources = {}
      rows = []
      notices = {}
      collecting = nil
      text.b.split("\n", -1).each.with_index(1) do |line, number|
        where = "#{TABLE}:#{number}"
        refuse_bytes(line, where: where)
        if collecting && line.match?(NOTICE_BODY)
          collecting << line.delete_prefix('#')
          next
        end
        collecting = nil
        tokens = line.partition('#').first.strip.split(/ +/)
        case tokens
        in []
          next
        in ['notice', *]
          raise TableError, "#{where}: a notice after the first source" unless sources.empty?
          raise TableError, "#{where}: #{line.inspect} is not notice NAME" unless tokens.size == 2 && tokens.last.match?(NAME)
          raise TableError, "#{where}: notice #{tokens.last} is declared already" if notices.key?(tokens.last)

          collecting = notices[tokens.last] = []
        in ['source', name, release, pin]
          raise TableError, "#{where}: a source after the first quirk row" unless rows.empty?
          raise TableError, "#{where}: #{name.inspect} is not a source name" unless name.match?(NAME)
          raise TableError, "#{where}: source #{name} is declared already" if sources.key?(name)
          raise TableError, "#{where}: #{pin.inspect} is not a commit or an archive's SHA-256" unless pin.match?(PIN) && pin == pin.downcase

          sources[name] = Source.new(origin: origin(name, where: where), release: release, pin: pin)
        in ['quirk', *]
          row = row(tokens.drop(1), kinds: kinds, sources: sources, where: where)
          if rows.any? && (rows.last.key <=> row.key) >= 0
            raise TableError, "#{where}: #{tokens[1]} #{tokens[2]} " \
                              "#{rows.last.key == row.key ? 'has a row already' : 'is out of order'}"
          end

          rows << row
        in ['source', *]
          raise TableError, "#{where}: source takes a name, a release and a pin"
        in [keyword, *]
          raise TableError, "#{where}: #{keyword} is not a line of the table"
        end
      end
      raise TableError, "#{TABLE}: no quirk row" if rows.empty?

      notices = notices.transform_values { |lines| lines.reverse.drop_while(&:empty?).reverse.freeze }
      check_notices(sources: sources, notices: notices)
      Table.new(rows: rows.freeze, sources: sources.freeze, notices: notices.freeze)
    end

    # Only printable ASCII and the space reach the tokenizer.
    def refuse_bytes(line, where:)
      byte = line.each_byte.find { |candidate| candidate > 0x7e || candidate < 0x20 }
      return unless byte

      kind = byte > 0x7f ? 'a byte above 0x7f' : 'a control byte'
      raise TableError, format('%s: %s, 0x%02x', where, kind, byte)
    end
    private_class_method :refuse_bytes

    # A quirk row's tokens after the keyword: the device, its range, kinds, from, citations.
    def row(tokens, kinds:, sources:, where:)
      id, range, *rest = tokens
      split = rest.index('from')
      raise TableError, "#{where}: a quirk row names its citations after from" unless split

      named = rest.take(split)
      cites = rest.drop(split + 1)
      vendor, product = device(id, where: where)
      low, high = range(range, where: where)
      raise TableError, "#{where}: a quirk row names no kind" if named.empty?
      raise TableError, "#{where}: a quirk row cites no source" if cites.empty?

      cites.each { |cite| cite(cite, sources: sources, where: where) }
      Row.new(vendor: vendor, product: product, low: low, high: high,
              kinds: kinds_of(named, kinds: kinds, where: where), cites: cites.freeze)
    end
    private_class_method :row

    def device(id, where:)
      match = ID.match(id.to_s)
      raise TableError, "#{where}: #{id.inspect} is not VVVV:PPPP" unless match && id == id.downcase

      [match[1].hex, match[2] == '*' ? nil : match[2].hex]
    end
    private_class_method :device

    def range(range, where:)
      match = RANGE.match(range.to_s)
      raise TableError, "#{where}: #{range.inspect} is not LLLL-HHHH" unless match && range == range.downcase

      low, high = match.captures.map(&:hex)
      raise TableError, "#{where}: the range #{range} ends before it starts" if low > high

      [low, high]
    end
    private_class_method :range

    def kinds_of(named, kinds:, where:)
      named.each do |kind|
        raise TableError, "#{where}: #{kind} is not a member of the enum #{KIND_ENUM}" unless kinds.include?(kind)
      end
      repeated = named.find { |kind| named.count(kind) > 1 }
      raise TableError, "#{where}: #{repeated} is named twice" if repeated

      named.freeze
    end
    private_class_method :kinds_of

    def cite(cite, sources:, where:)
      match = CITE.match(cite)
      raise TableError, "#{where}: #{cite.inspect} is not NAME or NAME:LINE" unless match

      code = sources.fetch(match[1]) { raise TableError, "#{where}: #{match[1]} is not a declared source" }.origin.code?
      raise TableError, "#{where}: #{cite} names no line of #{match[1]}" if code && !match[2]
      raise TableError, "#{where}: #{cite} names a line of #{match[1]}, whose rows are cited by name" if !code && match[2]
    end
    private_class_method :cite

    # erx_usb_quirks: lookup/3, over one clause of rows/2 for each vendor and product the
    # table names and one of vendor_rows/1 for each vendor with an every-product row.
    def erlang(table, kinds)
      by_product, by_vendor = table.rows.partition(&:product)
      product_clauses = by_product.group_by { |row| [row.vendor, row.product] }.map do |(vendor, product), group|
        format("rows(16#%04x, 16#%04x) ->\n    %s", vendor, product, ranges(group))
      end
      vendor_clauses = by_vendor.group_by(&:vendor).map do |vendor, group|
        format("vendor_rows(16#%04x) ->\n    %s", vendor, ranges(group))
      end
      <<~ERLANG
        %% #{ERXOS_COPYRIGHT}
        %% SPDX-License-Identifier: BSD-2-Clause
        #{attribution(table)}
        %% Generated by #{GENERATOR} from #{TABLE}; do not edit.
        -module(erx_usb_quirks).
        -moduledoc """
        The quirks of USB mass-storage devices (docs/design-usb.md, "Device
        quirks"): each device the table names, by vendor, product and bcdDevice
        range, with the behaviours of the stack it needs. erx_usb_claim calls
        lookup/3 once for a device, and hands its mass-storage function the kinds.
        """.

        -export([lookup/3, has/2]).
        -export_type([kind/0]).

        -type kind() :: #{kinds.join("\n              | ")}.

        -doc "Every kind of every row that names the device Vendor:Product at bcdDevice Release, sorted.".
        -spec lookup(0..16#ffff, 0..16#ffff, 0..16#ffff) -> [kind()].
        lookup(Vendor, Product, Release) ->
            lists:usort([Kind || {Low, High, Kinds} <- rows(Vendor, Product) ++ vendor_rows(Vendor),
                                 Low =< Release, Release =< High,
                                 Kind <- Kinds]).

        -doc """
        Whether Kinds, a device's lookup/3, holds Kind. Every consumer asks through
        has/2, whose contract takes only a member of kind(), so Dialyzer refuses a
        consumer that names a kind the enum does not have, as a renamed member would.
        """.
        -spec has(kind(), [kind()]) -> boolean().
        has(Kind, Kinds) ->
            lists:member(Kind, Kinds).

        %% The rows of a vendor and product, each its range and kinds.
        #{(product_clauses + ["rows(_Vendor, _Product) ->\n    []"]).join(";\n")}.

        %% The rows of every product of a vendor.
        #{(vendor_clauses + ["vendor_rows(_Vendor) ->\n    []"]).join(";\n")}.
      ERLANG
    end
    private_class_method :erlang

    # What the generated module says of each declared source, in declaration order: for a
    # source of code, its release and its notice; for one of facts, that its rows are
    # facts.
    def attribution(table)
      table.sources.map do |name, source|
        if source.origin.code?
          notice = table.notices.fetch(name).map { |line| "%%#{line}".rstrip }
          "%% Rows from #{name} #{source.release} derive from its code, under this notice:\n#{notice.join("\n")}"
        else
          "%% Rows from #{name} #{source.release} are facts only, with no notice."
        end
      end.join("\n")
    end
    private_class_method :attribution

    def ranges(group)
      entries = group.map { |row| format('{16#%04x, 16#%04x, [%s]}', row.low, row.high, row.kinds.join(', ')) }
      "[#{entries.join(",\n     ")}]"
    end
    private_class_method :ranges
  end
end
