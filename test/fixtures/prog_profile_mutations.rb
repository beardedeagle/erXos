# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'prog_profile_frames'
require_relative '../../tools/lib/erx/abi_protocol'

# The differential test's mutations generated from the program protocol's model
# (docs/design-abi.md#program-protocol): for each base value of BASES, each kind it holds
# and each rule the kind carries, one frame whose first broken rule, for a reader in stream
# order, is that rule, at the kind's last value in that base (the last non-empty one for a
# list), with the refusal both checks must give as "REASON KIND". Both checks stop at the
# first refusal, so a value past a range may also break a frame-wide rule judged later.
# The frame-wide rules (unique in each base that holds two values of the unique kind,
# refers and each total in the start base) and two wire faults (a map key repeated in each
# map, each frame truncated), which both checks name by the frame, join them. A rule no
# frame within the bound reaches first (a list maximum past what its keys or the frame
# bound allow), and a kind no base holds, give no mutation; the skipped list names each
# once, and only when no other base reaches it.
module ProgProfileMutations
  Tuple = ProgProfileFrames::Tuple
  Etf = ProgProfileFrames::Etf

  # name: a String; frame: the frame's name; bytes: the frame; verdict: "REASON KIND";
  # busy: a reply frame's busy slots as the driver reads them ("3:kill"), or nil.
  Mutation = Data.define(:name, :frame, :bytes, :verdict, :busy)
  # A map written with its pairs in this order, which may repeat a key, as no Hash can.
  Pairs = Data.define(:pairs)

  # The first of the fresh unique values a list past its maximum takes, above BASE's.
  FRESH = 1000
  BASE_MAX = { 'u8' => 0xff, 'u16' => 0xffff, 'u32' => 0xffff_ffff, 'u64' => 0xffff_ffff_ffff_ffff,
               'i64' => 0x7fff_ffff_ffff_ffff }.freeze

  def self.t(*items) = Tuple.new(items: items)

  # A start value that holds every kind of the start frame, each list sorted as a
  # builder sorts it; test/erlang/erx_prog_profile_diff.erl's base/0.
  BASE = {
    pid: 2, ppid: 1, pgid: 2, argv: %w[prog a], env: ['HOME=/'], cwd: '/home/u',
    spawn: true, sigmask: %i[sigint sigterm], sigignore: [], umask: 0o22, data_area: t(100, 4),
    fds: [t(0, t(:tty, 1, :read)), t(1, t(:tty, 1, :write)), t(2, t(:dup, 1)),
          t(3, t(:pipe, :write, t(1, 2), { wend: 1, ring: 101, rpage: 102, size: 16_384, readers: [t(0, 103)] })),
          t(4, t(:pipe, :read, t(2, 3), { rix: 0, lock: 104, wends: 2,
                                          writers: [t(1, 105, 106, 65_536, t(:open, 107)),
                                                    t(2, 112, 113, 16_384, :gone)],
                                          readers: [] })),
          t(5, t(:socketpair, t(3, 1), { rix: 1, lock: 108, wends: 2, writers: [], readers: [t(0, 109)] },
                 t(4, 1), { wend: 2, ring: 110, rpage: 111, size: 65_536, readers: [] })),
          t(6, t(:file, 7, :read_write)), t(7, t(:dir, 8)), t(8, t(:socket, 9)), t(9, :null),
          t(10, t(:mem, 16, 2))],
    image: t(:object, 0xffff_ffff_ffff_ff00)
  }.freeze

  # Each frame's base values: [frame, value] or, for a reply, [frame, value, busy] with the
  # request case its slot holds; start's BASE, one value of each case of the notices and
  # reports (docs/design-pipes.md#the-program-protocol), and of each request and its reply,
  # pipe's ok naming BASE's read end and write end.
  BASES = [
    ['start', BASE],
    ['notice', t(:closed, 1, 2)], ['notice', t(:drained, 1, 2, 3)],
    ['report', t(:pipe_writer, 1, 2, 3, 101, 102, 16_384, 103, :open)],
    ['report', t(:pipe_writer_gone, 1, 2, 3)], ['report', t(:pipe_reader, 1, 2, 63, 101, :gone)],
    ['report', t(:pipe_reader_gone, 1, 2, 0)], ['report', t(:pipe_lost, 1, 2)],
    ['report', :pipe_server_lost],
    ['request', t(:kill, 2, :sigint)], ['request', t(:probe, 2)], ['request', t(:pipe, %i[cloexec nonblock])],
    ['reply', :ok, '3:kill'], ['reply', t(:error, :eperm), '3:kill'],
    ['reply', :ok, '3:probe'], ['reply', t(:error, :esrch), '3:probe'],
    ['reply', t(:ok, *BASE.fetch(:fds).values_at(4, 3).map { |fd| fd.items.last }), '3:pipe'],
    ['reply', t(:error, :emfile), '3:pipe'],
    ['request', t(:file, :lopen, '/w', 0)], ['request', t(:file, :lcreate, 'f', 0x241, 0o644)],
    ['request', t(:file, :read, 3, 65_536, 15)], ['request', t(:file, :write, 0, 1, 0)],
    ['request', t(:file, :clunk, 7)],
    ['reply', t(:ok, 7), '3:file_lopen'], ['reply', t(:ok, 9), '3:file_lcreate'],
    ['reply', t(:ok, 0), '3:file_read'], ['reply', t(:error, :eio), '3:file_write'],
    ['reply', :ok, '3:file_clunk'],
    ['request', t(:file, :pread, 3, 0, 65_536, 15)], ['request', t(:file, :pwrite, 0, (2**63) - 1, 1, 0)],
    ['request', t(:local, :seek, 1, -(2**63), :bof)], ['request', t(:local, :seek, 1, (2**63) - 1, :eof)],
    ['request', t(:local, :seek, 1, -1, :cur)],
    ['reply', t(:ok, 65_536), '3:file_pread'], ['reply', t(:error, :enospc), '3:file_pwrite'],
    ['reply', t(:ok, 0), '3:local_seek'], ['reply', t(:ok, (2**63) - 1), '3:local_seek'],
    ['reply', t(:error, :eoverflow), '3:local_seek'],
    ['request', t(:file, :getattr, 3)], ['reply', t(:error, :eoverflow), '3:file_getattr'],
    ['reply', t(:ok, {}), '3:file_getattr'],
    ['reply', t(:ok, { mode: 0o100644, nlink: 0xffff_ffff, uid: 0, gid: 0xffff_ffff, size: (2**63) - 1,
                       atime: -(2**63), atime_nsec: 999_999_999, mtime: (2**63) - 1, mtime_nsec: 0,
                       ctime: 0, ctime_nsec: 1, ino: (2**64) - 1, dev: 0, rdev: 1 }), '3:file_getattr'],
    ['request', t(:file, :mkdir, 'd', 0o755)], ['request', t(:file, :unlinkat, 'd', 0x200)],
    ['request', t(:file, :access, 'd', 6, :follow)], ['request', t(:file, :chmod, 'd', 0o644, :nofollow)],
    ['request', t(:file, :truncate, 'd', 3)], ['request', t(:file, :fsync, 0)],
    ['request', t(:file, :ftruncate, 0, 7)], ['request', t(:file, :fchmod, 0, 0o600)],
    ['request', t(:file, :renameat, 'a', 'b')], ['request', t(:file, :stat, 'l', :nofollow)],
    ['reply', :ok, '3:file_mkdir'], ['reply', t(:error, :enotempty), '3:file_unlinkat'],
    ['reply', t(:ok, { mode: 0o40755 }), '3:file_stat']
  ].freeze

  module_function

  # The mutations of protocol (the erx_prog model of Erx::ABI), and the rules skipped.
  # One generator walks each base; the start base alone carries the refers and total
  # rules, and the first base of each frame gives that frame's truncation.
  def from(protocol)
    generators = BASES.map { |frame, base, busy| Generator.new(protocol, frame: frame, base: base, busy: busy) }
    held = generators.flat_map(&:kinds_held).uniq
    unreached = (protocol.fetch(:kinds).keys - held).map do |kind|
      Generator::Skip.new(why: "#{kind}: no base holds a value of it")
    end
    results = [*generators.flat_map(&:kind_results),
               *generators.select { |generator| generator.frame == 'start' }.flat_map(&:refers_and_totals),
               *generators.uniq(&:frame).flat_map(&:wire_faults), *unreached].uniq
    mutations, skips = results.partition { |result| result.is_a?(Mutation) }
    [mutations, unreached_rules(mutations, skips)]
  end

  # The reasons of skips, "KIND RULE: why", for the rules no mutation's "RULE KIND" verdict
  # reaches, the first of each rule's alone: a rule one base cannot reach another may.
  def unreached_rules(mutations, skips)
    reached = mutations.to_set { |mutation| mutation.verdict.split.reverse.join(' ') }
    skips.map(&:why).uniq { |why| why.split(':').first }.reject { |why| reached.include?(why.split(':').first) }
  end

  # The frame of value with tag, at the protocol's version 1, on slot when it is one.
  def frame(value, tag: :erx_start, slot: nil) = Etf.frame(encode(t(tag, 1, *slot, value)))

  def encode(value)
    case value
    in Integer if value.between?(0, 255) then Etf.small(value)
    in Integer if value.between?(-(2**31), (2**31) - 1) then Etf.int(value)
    in Integer then Etf.small_big(value)
    in String then Etf.binary(value)
    in Symbol | true | false then Etf.atom(value.to_s)
    in [] then Etf::NIL
    in Array then Etf.list(value.map { |item| encode(item) })
    in Tuple then Etf.tuple(*value.items.map { |item| encode(item) })
    in Hash then encode(Pairs.new(pairs: value.to_a))
    in Pairs then Etf.map(value.pairs.map { |key, item| [encode(key), encode(item)] })
    end
  end

  # The walk over one base value of one frame and the rules of each kind it holds. A
  # place is a kind with the path to one of its values: list indexes, tuple positions
  # and map keys.
  class Generator
    Place = Data.define(:kind, :path)
    # A rule no frame within the bound breaks alone, and why.
    Skip = Data.define(:why)
    public_constant :Skip

    attr_reader :frame

    # frame: the frame's name in the protocol; base: a value of that frame every rule accepts;
    # busy: for a reply frame, "SLOT:CASE", the request case its slot holds.
    def initialize(protocol, frame:, base:, busy: nil)
      @protocol = protocol
      @kinds = protocol.fetch(:kinds)
      @frame_max = protocol.dig(:frame_max, :value)
      model = protocol.fetch(:frames).find { |item| item.fetch(:name) == frame }
      @tag = model.fetch(:tag).to_sym
      @frame = frame
      @base = base
      @busy = busy
      slot, request = busy&.split(':')
      # A request takes slot 0; a reply the busy slot, its value of the kind its request case replies with.
      @slot = (slot || 0).to_i if model.fetch(:slot)
      root = request ? model.fetch(:replies).to_h.fetch(request) : model.fetch(:kind)
      # Mutation names carry the union case of a notice or report base.
      @label = case base
               in Tuple then "#{frame}_#{base.items.first}"
               in Symbol then "#{frame}_#{base}"
               else frame
               end
      @places = places(root, base, [])
    end

    def kinds_held = @places.map(&:kind).uniq

    # A Mutation, or a Skip, for each rule of each kind the base holds, and the unique rule.
    def kind_results = [*kinds_held.flat_map { |kind| kind_mutations(kind) }, *unique]

    # refers: a key its list lacks; each total: the last text summed into it grown until
    # the sum is one past its maximum.
    def refers_and_totals
      [*@protocol.fetch(:refers).map { |rule| refers(rule) }, *@protocol.fetch(:totals).keys.map { |name| total(name) }]
    end

    # Bytes no term of the wire grammar: the frame cut short by a byte.
    def wire_faults
      bytes = ProgProfileMutations.frame(@base, tag: @tag, slot: @slot)
      [Mutation.new(name: "#{@frame}_truncated", frame: @frame, bytes: bytes[0...-1], verdict: "malformed #{@frame}",
                    busy: @busy)]
    end

    private

    def places(kind, value, path)
      inner = case @kinds[kind]&.fetch(:form)
              when 'list' then value.each_with_index.map { |item, i| [@kinds[kind].fetch(:element), item, path + [i]] }
              when 'tuple' then @kinds[kind].fetch(:elements).each_with_index.map { |k, i| [k, value.items[i], path + [i]] }
              when 'map'
                @kinds[kind].fetch(:fields).filter_map do |key, k|
                  [k, value[key.to_sym], path + [key.to_sym]] if value.key?(key.to_sym)
                end
              when 'union' then union_fields(@kinds[kind], value, path)
              else []
              end
      [Place.new(kind: kind, path: path), *inner.flat_map { |k, item, at| places(k, item, at) }]
    end

    # The fields of the case value takes, each with its kind and path.
    def union_fields(kind, value, path)
      return [] unless value.is_a?(Tuple)

      item = kind.fetch(:cases).find do |c|
        atoms = c.fetch(:atoms).map(&:to_sym)
        value.items.size == atoms.size + c.fetch(:fields).size && value.items.first(atoms.size) == atoms
      end
      item.fetch(:fields).each_with_index.map do |k, i|
        at = item.fetch(:atoms).size + i
        [k, value.items[at], path + [at]]
      end
    end

    def at(value, path) = path.reduce(value) { |item, step| item.is_a?(Tuple) ? item.items[step] : item[step] }

    def put(value, path, new)
      return new if path.empty?

      step, *rest = path
      case value
      in Tuple then Tuple.new(items: value.items.dup.tap { |items| items[step] = put(items[step], rest, new) })
      in Array then value.dup.tap { |items| items[step] = put(items[step], rest, new) }
      in Hash then value.merge(step => put(value[step], rest, new))
      end
    end

    # Where a kind's rules apply: its last place, or for a list its last non-empty one.
    def place(kind)
      all = @places.select { |item| item.kind == kind }
      all.reverse.find { |item| !(at(@base, item.path).is_a?(Array) && at(@base, item.path).empty?) } || all.last
    end

    def mutation(name, value, verdict)
      Mutation.new(name: "#{@label}_#{name}", frame: @frame,
                   bytes: ProgProfileMutations.frame(value, tag: @tag, slot: @slot), verdict: verdict, busy: @busy)
    end

    # One mutation for each rule of kind, each replacing its value at its place.
    def kind_mutations(kind)
      where = place(kind)
      value = at(@base, where.path)
      rules(kind, value).map do |rule, new, reason|
        next Skip.new(why: "#{kind} #{rule}: #{new.why}") if new.is_a?(Skip)

        # Bytes that are no term are named by the frame, whatever kind they hold.
        verdict = reason == 'malformed' ? "malformed #{@frame}" : "#{reason} #{kind}"
        mutation("#{kind}_#{rule}", put(@base, where.path, new), verdict)
      end
    end

    # [rule, value breaking it, reason] for each rule of kind; the value is a Skip
    # for a rule no frame within the bound breaks alone.
    def rules(kind, value)
      model = @kinds[kind]
      case model&.fetch(:form) || (Erx::ABI::Protocols::NAMED_NUMBERS.key?(kind) ? 'named' : kind)
      when 'integer' then integer_rules(model)
      when 'text' then text_rules(model)
      when 'list' then list_rules(kind, model, value)
      when 'tuple' then [[:arity, Tuple.new(items: value.items[0...-1]), 'shape']]
      when 'map' then map_rules(model, value)
      when 'union' then [[:no_case, :erlang, 'no_case'], [:shape, 1, 'shape']]
      when 'boolean' then [[:shape, :undefined, 'shape']]
      when 'named' then [[:unknown, :erlang, 'range'], [:shape, 1, 'shape']]
      else []
      end
    end

    def integer_rules(model)
      values = model[:values]&.map { |item| item.fetch(:value) }
      low = model.dig(:min, :value) || 0
      high = model.dig(:max, :value) || BASE_MAX.fetch(model.fetch(:base))
      rules = [[:shape, :erlang, 'shape']]
      rules << [:value, (low..high).find { |n| !values.include?(n) }, 'range'] if values
      # A signed kind, an offset or a time, is refused below its range whatever its least value.
      rules << [:below, low - 1, 'range'] if !values && (low.positive? || model[:signed])
      # One past the maximum, also when that is the base's own: an integer wider than the base.
      wider = high < BASE_MAX.fetch(model.fetch(:base)) || model.fetch(:base) != 'u64'
      rules << [:above, high + 1, 'range'] if !values && wider
      rules << [:except, model.dig(:except, :value), 'range'] if model[:except]
      rules
    end

    def text_rules(model)
      max = model.dig(:max, :value)
      lead = if model.fetch(:path) then '/'
             elsif model.fetch(:assign) then 'a='
             else ''
             end
      rules = [[:shape, 1, 'shape'], [:length, lead + ('c' * (max + 1 - lead.size)), 'length']]
      rules << [:utf8, "#{lead}c\xff".b, 'utf8'] if model.fetch(:utf8)
      rules << [:nul, "#{lead}c\0", 'text'] if model.fetch(:refuse).include?('nul')
      rules += [[:no_name, '=x', 'text'], [:no_assign, 'x', 'text']] if model.fetch(:assign)
      rules += [[:relative, 'c/d', 'text'], [:dotdot, '/c/../d', 'text']] if model.fetch(:path)
      rules
    end

    def list_rules(kind, model, value)
      rules = [[:shape, 1, 'shape'], [:length, longest(kind, model, value), 'length']]
      rules << [:order, repeated(model, value), 'order'] if model.fetch(:ascending) && !value.empty?
      rules
    end

    # The list with an element repeated, within its maximum, so only its order breaks: a copy
    # of its last appended, or at its maximum its last replaced by a copy of the one before.
    def repeated(model, value)
      copy = ->(item) { fresh(model.fetch(:element), item, (FRESH..).each) }
      return value + [copy.call(value.last)] if value.size < model.dig(:max, :value)
      return Skip.new(why: 'no two elements to repeat') if value.size < 2

      value[0...-1] + [copy.call(value[-2])]
    end

    # The list one element past its maximum, its first max elements in order: an
    # ascending list's keys counting up from its key kind's least value.
    def longest(kind, model, value)
      max = model.dig(:max, :value)
      return Skip.new(why: 'no element to copy') if value.empty?

      items = if model.fetch(:ascending)
                key = (@kinds[model.fetch(:element)] || {})[:elements]&.first
                low = @kinds.dig(key, :min, :value)
                high = @kinds.dig(key, :max, :value)
                return Skip.new(why: 'its keys are no integers to count up') if low.nil? || high.nil?
                return Skip.new(why: "keys run out at #{high - low + 1}") if high - low + 1 < max

                (0...max).map { |i| put(value.last, [0], low + i) } + [value.last]
              else
                Array.new(max + 1, value.last)
              end
      numbers = (FRESH..).each
      items = items.map { |item| fresh(model.fetch(:element), item, numbers) }
      size = ProgProfileMutations.frame(put(@base, place(kind).path, items), tag: @tag, slot: @slot).bytesize
      size > @frame_max ? Skip.new(why: "#{size} bytes, past the frame bound") : items
    end

    # item with each value of the unique kind a fresh number, so its copies break no
    # unique rule, which the Erlang grammar judges at each value and the C check at the end.
    def fresh(kind, item, numbers)
      unique = @protocol.fetch(:unique)
      places(kind, item, []).select { |where| where.kind == unique }.reduce(item) do |value, where|
        put(value, where.path, numbers.next)
      end
    end

    # A map's rules; a map of optional keys alone has no key to leave out, and a
    # value with fewer than two pairs no second pair to put under the first's key.
    def map_rules(model, value)
      required = model.fetch(:fields).map(&:first) - model.fetch(:optional)
      pairs = value.to_a
      rules = [[:shape, 1, 'shape']]
      rules << [:key_missing, value.reject { |key, _| key == required.first.to_sym }, 'key'] unless required.empty?
      rules << [:key_unknown, value.merge(erlang: 1), 'key']
      # The second pair under the first pair's key: a key repeated, which no decoder accepts.
      repeated = Pairs.new(pairs: [pairs[0], [pairs[0][0], pairs[1][1]], *pairs[2..]]) if pairs.size >= 2
      rules << [:key_repeated, repeated, 'malformed'] if repeated
      rules
    end

    # A value of the unique kind repeated, in a base that holds two of them.
    def unique
      name = @protocol.fetch(:unique)
      all = @places.select { |item| item.kind == name }
      return [] if name.nil? || all.size < 2

      [mutation("#{name}_unique", put(@base, all.last.path, at(@base, all.first.path)), "unique #{name}")]
    end

    def refers(rule)
      keys = at(@base, place(rule.fetch(:list)).path).map { |item| item.items.first }
      absent = (rule.fetch(:low)...(rule.fetch(:low) + rule.fetch(:range))).find { |key| !keys.include?(key) }
      mutation("#{rule.fetch(:kind)}_refers", put(@base, place(rule.fetch(:kind)).path, absent), "refers #{rule.fetch(:kind)}")
    end

    def total(name)
      summed = @places.select { |item| @kinds.dig(item.kind, :sum) == name }
      sum = summed.sum { |item| at(@base, item.path).bytesize + 1 }
      last = summed.last
      text = at(@base, last.path) + ('c' * (@protocol.dig(:totals, name, :value) - sum + 1))
      if text.bytesize > @kinds.dig(last.kind, :max, :value)
        return Skip.new(why: "#{name} total: its last text would pass its own maximum")
      end

      mutation("#{name}_total", put(@base, last.path, text), "total #{name}")
    end
  end
end
