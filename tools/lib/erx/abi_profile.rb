# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

module Erx
  module ABI
    module Protocols
      # The rules a frame protocol's table must meet before anything is
      # generated from it (docs/design-abi.md, "Program protocol"): kinds
      # nest at most DEPTH_MAX deep, the C check's stack; a union's cases are
      # told apart by arity and leading atoms; an ascending list has an
      # integer or atom key; a unique kind is never a list's element; a
      # refers names a list of tuples keyed by a small integer range that
      # occurs once in a frame. Each rule is checked here, so the emitters
      # only render.
      module Profile
        DEPTH_MAX = 16
        # ERX_PROFILE_SLOTS of erx/profile.h: the slots a request takes, 0 to SLOTS - 1.
        SLOTS = 16
        REFERS_RANGE_MAX = 4096
        # ERX_PROFILE_TOTALS_MAX of erx/profile.h.
        TOTALS_MAX = 8
        # The members that describe 9P2000.L's bytes, which a frame protocol refuses.
        NINE_P_ONLY = 'length, packed, local, errors, operation, writes and check describe 9P2000.L ' \
                      'and fail in a frame protocol'

        module_function

        # A file protocol takes none of the frame protocol's members.
        def operation_kinds!(declaration, kinds)
          kinds.each do |name, kind|
            frame_only = case kind.fetch(:form)
                         when 'union' then true
                         when 'map' then !kind.fetch(:optional).empty?
                         when 'integer'
                           # The file protocol's emitters read one of these per integer.
                           if %i[max values atom except].count { |option| kind[option] } > 1
                             declaration.fail!("kind #{name}: a file protocol's integer takes one of max, values, or ATOM and except")
                           end
                           kind[:capability] || kind[:identity] || kind[:signed] || kind[:unique] || kind[:refers] || kind[:min]
                         when 'text'
                           if kind.fetch(:max).fetch(:value) > LENGTHS.fetch(kind.fetch(:length))
                             declaration.fail!("kind #{name}: max past its #{kind.fetch(:length)} length")
                           end
                           kind[:sum] || kind.fetch(:assign) || kind.fetch(:path)
                         when 'list' then kind.fetch(:ascending)
                         end
            references = [*kind.fetch(:elements, []), kind[:element], *kind.fetch(:fields, []).map(&:last)]
            next unless frame_only || references.intersect?(FRAME_BUILTINS)

            declaration.fail!("kind #{name} uses a member only a frame protocol takes")
          end
        end

        def frames(declaration, name:, kinds:, frames:, totals:, version:, reader:, constants:, named:, nine_p:)
          declaration.fail!('a frame protocol requires version N') unless version
          declaration.fail!(NINE_P_ONLY) if nine_p || nine_p_kinds?(kinds)
          frame_rules!(declaration, frames)
          frames = reply_rules!(declaration, frames, kinds)
          used = Protocols.used_kinds(kinds, frames.flat_map { |frame| frame_kinds(frame) })
          unused = kinds.keys - used
          declaration.fail!("unused kinds #{unused.join(' ')}") unless unused.empty?
          kinds.each { |kind_name, kind| kind_rules!(declaration, kind_name, kind, kinds, totals) }
          u64_rule!(declaration, kinds)
          summed = kinds.values.filter_map { |kind| kind[:sum] }.uniq
          declaration.fail!("unused totals #{(totals.keys - summed).join(' ')}") unless (totals.keys - summed).empty?
          frame_limit = "#{name.delete_prefix('erx_')}_frame_max"
          declaration.fail!("a frame protocol needs the limit #{frame_limit}") unless constants.key?(frame_limit)
          depth = frames.flat_map { |frame| frame_kinds(frame) }.map { |kind| depth(kind, kinds) }.max
          declaration.fail!("kinds nest #{depth} deep, past #{DEPTH_MAX}") if depth > DEPTH_MAX
          unique = kinds.select { |_, kind| kind[:unique] }.keys
          declaration.fail!('a protocol has at most one unique kind') if unique.size > 1
          declaration.fail!("a protocol has at most #{TOTALS_MAX} totals") if totals.size > TOTALS_MAX
          capabilities = capability_fields(declaration, kinds, frames)
          refers = kinds.select { |_, kind| kind[:refers] }.map do |kind_name, kind|
            refers_rule(declaration, kind_name, kind, kinds, frames)
          end
          { name: name, module: "#{name}_grammar", source: declaration.line.path, version: version, reader: reader,
            kinds: kinds.freeze, totals: totals.freeze,
            frames: frames.map { |frame| frame.except(:line).freeze }.freeze,
            frame_max: { value: constants.fetch(frame_limit).value, constant: frame_limit }.freeze,
            depth: depth, unique: unique.first, refers: refers.freeze,
            capabilities: capabilities, named: named.select { |word, _| referenced?(word, kinds, frames) } }.freeze
        end

        # The kinds a frame's value may take: its kind, or for a reply frame
        # the reply kind of each case of its request's union.
        def frame_kinds(frame) = frame.fetch(:kind) ? [frame.fetch(:kind)] : frame.fetch(:replies).map(&:last)

        # The replies (docs/design-abi.md, "Program protocol"): each slotted
        # frame to the program is a reply frame naming a slotted frame from the
        # program, its request, whose union's every case has a reply line;
        # no other union has one. Each reply frame gains replies, the
        # [case C name, reply kind] of each case, in the union's order, which
        # is the order of the C request ids.
        def reply_rules!(declaration, frames, kinds)
          frames = frames.map do |frame|
            next frame unless frame.fetch(:direction) == 'to' && frame.fetch(:slot)

            fail = ->(message) { frame.fetch(:line).fail!("frame #{frame.fetch(:name)}: #{message}") }
            fail.call('a slotted frame to the program is a reply frame: frame NAME to TAG slot reply REQUEST') unless frame.key?(:request)
            fail.call('a reply frame\'s name names no kind') if kinds.key?(frame.fetch(:name))
            request = frames.find { |item| item.fetch(:name) == frame.fetch(:request) }
            unless request && request.fetch(:direction) == 'from' && request.fetch(:slot)
              fail.call("a reply frame names a slotted frame from the program, not #{frame.fetch(:request)}")
            end
            union = request.fetch(:kind)
            fail.call("request #{request.fetch(:name)}'s kind #{union} is no union") unless kinds.dig(union, :form) == 'union'
            missing = kinds.fetch(union).fetch(:cases).find { |item| item.fetch(:reply).nil? }
            fail.call("case #{missing.fetch(:c_name)} of #{union} has no reply line") if missing
            # A reply kind is a union, whose cases the capability walk reads, so no handle escapes it.
            plain = kinds.fetch(union).fetch(:cases).find { |item| kinds.dig(item.fetch(:reply), :form) != 'union' }
            fail.call("case #{plain.fetch(:c_name)}'s reply #{plain.fetch(:reply)} is no union") if plain
            replies = kinds.fetch(union).fetch(:cases).map { |item| [item.fetch(:c_name), item.fetch(:reply)].freeze }
            frame.merge(union: union, replies: replies.freeze).freeze
          end
          answered = frames.filter_map { |frame| frame[:union] }
          stray = kinds.find do |kind_name, kind|
            kind.fetch(:form) == 'union' && !answered.include?(kind_name) && kind.fetch(:cases).any? { |item| item.fetch(:reply) }
          end
          declaration.fail!("union #{stray.first}: only a request union a reply frame answers takes reply lines") if stray
          frames
        end

        # Whether a kind or a frame names the kind word.
        def referenced?(word, kinds, frames)
          kinds.values.any? { |kind| inner_kinds(kind).include?(word) } ||
            frames.any? { |frame| frame_kinds(frame).include?(word) }
        end

        # A capability is a value of a kind declared "capability NAME"
        # (Protocols.capability_kind); u64_rule! leaves a frame protocol no
        # other 64-bit kind but an offset, a time or an identity, which the generator
        # types apart.
        def capability?(kinds, name)
          kinds.dig(name, :capability) == true
        end

        # Whether a value of kind name holds a capability anywhere within it.
        def holds_capability?(kinds, name)
          return true if capability?(kinds, name)

          kind = kinds[name]
          return false unless kind

          inner_kinds(kind).any? { |item| holds_capability?(kinds, item) }
        end

        # The kinds a kind's elements, fields or cases' fields name directly.
        def inner_kinds(kind)
          [*kind.fetch(:elements, []), kind[:element], *kind.fetch(:fields, []).map(&:last),
           *kind.fetch(:cases, []).flat_map { |item| item.fetch(:fields) }].compact
        end

        # For each union a report carries, an unslotted frame to the program,
        # whose cases hold capabilities, each case's C name and the positions
        # of its fields that are capabilities, which the C emitter walks to
        # name what a value installed, for the program to close those of a
        # report it does not apply. A frame from the program installs nothing,
        # and a reply's capabilities are its requester's, which takes the reply
        # whole, so neither needs the walk. The walk reads a case's own fields
        # only, so a case holding a capability inside another kind is refused
        # rather than left for the walk to miss.
        def capability_fields(declaration, kinds, frames)
          to_program = frames.select { |frame| frame.fetch(:direction) == 'to' && frame.fetch(:kind) }
          to_program.flat_map { |frame| frame_kinds(frame) }.uniq.filter_map do |union|
            next unless kinds.dig(union, :form) == 'union'

            cases = kinds.fetch(union).fetch(:cases).to_h do |item|
              fields = item.fetch(:fields)
              nested = fields.find { |field| !capability?(kinds, field) && holds_capability?(kinds, field) }
              if nested
                declaration.fail!("union #{union}'s case #{item.fetch(:c_name)} holds a capability inside #{nested}")
              end
              [item.fetch(:c_name), fields.each_index.select { |at| capability?(kinds, fields[at]) }.freeze]
            end
            [union, cases.freeze] if cases.values.any?(&:any?)
          end.to_h.freeze
        end

        # A capability handle is 64 bits (erx_abi.txt's scalar cap), so a
        # frame protocol's every u64 is a capability: an integer kind of base
        # u64 that is not one, or u64 itself as an element or field, fails.
        # A handle spelled any other way, null or not, is then refused, not
        # left for the walk to miss. A 64-bit file offset is declared
        # offset NAME (Protocols.offset_kind), whose base, i64, is its own and
        # whose C type is int64_t, so it is never read as a handle nor a
        # handle as it. A file's or a tree's number is declared identity NAME
        # (Protocols.identity_kind), of base u64 but whose C type is a struct of
        # its own, which the capability walk never reads.
        def u64_rule!(declaration, kinds)
          offender, = kinds.find do |_, kind|
            plain = kind.fetch(:form) == 'integer' && kind.fetch(:base) == 'u64' && !kind[:capability] && !kind[:identity]
            plain || inner_kinds(kind).include?('u64')
          end
          return unless offender

          declaration.fail!("kind #{offender}: a frame protocol's u64 is a capability: declare it capability NAME, an offset offset NAME, or a file's or tree's number identity NAME")
        end

        def nine_p_kinds?(kinds)
          kinds.values.any? do |kind|
            kind[:length_given] || kind[:packed] || kind[:local] || kind[:atom]
          end
        end

        def frame_rules!(declaration, frames)
          names = frames.map { |frame| frame.fetch(:name) }
          declaration.fail!('duplicate frame') unless names.uniq.size == names.size
          forms = frames.map { |frame| frame.values_at(:direction, :tag, :slot) }
          declaration.fail!('two frames of one direction share a tag and slot form') unless forms.uniq.size == forms.size
        end

        def kind_rules!(declaration, kind_name, kind, kinds, totals)
          fail = ->(message) { declaration.fail!("kind #{kind_name}: #{message}") }
          fail.call('a kind is unique or refers, not both') if kind[:unique] && kind[:refers]
          case kind.fetch(:form)
          when 'union' then union_rules!(kind, fail)
          when 'list'
            fail.call('a unique kind is never a list\'s element') if kinds.dig(kind.fetch(:element), :unique)
            fail.call('an ascending list needs an integer or atom key') if kind.fetch(:ascending) && !key_kind(kind, kinds)
          when 'text'
            fail.call("sum names no total #{kind[:sum]}") if kind[:sum] && !totals.key?(kind[:sum])
            fail.call("a frame protocol's text refuses only nul") unless (kind.fetch(:refuse) - ['nul']).empty?
          end
        end

        # A case without fields is its single atom; cases with fields of one
        # arity and one case atom carry as many literal atoms, and differ in them.
        def union_rules!(kind, fail)
          cases = kind.fetch(:cases)
          names = cases.map { |item| item.fetch(:c_name) }
          fail.call('two cases share a C name') unless names.uniq.size == names.size
          atoms, tuples = cases.partition { |item| item.fetch(:fields).empty? }
          fail.call('a case without fields has no literal atoms') if atoms.any? { |item| item.fetch(:atoms).size > 1 }
          tuples.group_by { |item| [item.fetch(:atoms).size + item.fetch(:fields).size, item.fetch(:atoms).first] }
                .each_value do |group|
            selectors = group.map { |item| item.fetch(:atoms) }
            next if selectors.map(&:size).uniq.size == 1 && selectors.uniq.size == selectors.size

            fail.call('two cases are selected by the same arity and leading atoms')
          end
        end

        # The kind an ascending list orders by: its element's, or its first
        # field's when the element is a tuple; nil when that is no integer or atom.
        def key_kind(list, kinds)
          element = list.fetch(:element)
          element = kinds.dig(element, :elements)&.first || element if kinds.dig(element, :form) == 'tuple'
          kind = kinds[element]
          return element if FRAME_BUILTINS.include?(element) || BASE_KINDS.include?(element) && element != 'alias'
          # The C check compares keys as u64, so a signed kind, an offset or a time, is none.
          return element if kind && kind.fetch(:form) == 'integer' && !kind[:signed]
          return element if kind && kind.fetch(:form) == 'union' && kind.fetch(:cases).all? { |item| item.fetch(:fields).empty? }

          nil
        end

        def refers_rule(declaration, kind_name, kind, kinds, frames)
          fail = ->(message) { declaration.fail!("kind #{kind_name}: #{message}") }
          list = kinds[kind.fetch(:refers)]
          fail.call("refers names no list #{kind[:refers]}") unless list && list.fetch(:form) == 'list'
          tuple = kinds[list.fetch(:element)]
          fail.call('refers names a list whose elements are not tuples') unless tuple && tuple.fetch(:form) == 'tuple'
          key = tuple.fetch(:elements).first
          key_low, key_high = bounds(key, kinds) || fail.call('the list it refers to has no integer key')
          fail.call("the key ranges over more than #{REFERS_RANGE_MAX} values") if key_high - key_low + 1 > REFERS_RANGE_MAX
          low, high = bounds(kind_name, kinds)
          fail.call('its range is not within the key\'s') unless low >= key_low && high <= key_high
          if frames.flat_map { |frame| frame_kinds(frame) }.any? { |root| occurrences(root, kind.fetch(:refers), kinds) > 1 }
            fail.call("#{kind[:refers]} can occur twice in one frame")
          end
          { kind: kind_name, list: kind.fetch(:refers), key: key, low: key_low, range: key_high - key_low + 1 }.freeze
        end

        # The least and greatest value of an integer kind.
        def bounds(name, kinds)
          kind = kinds[name]
          return [0, (1 << INTEGER_BITS.fetch(name)) - 1] if INTEGER_BITS.key?(name)
          return nil unless kind && kind.fetch(:form) == 'integer'

          values = kind[:values]&.map { |item| item.fetch(:value) }
          [values&.min || kind.dig(:min, :value) || 0,
           values&.max || kind.dig(:max, :value) || (1 << INTEGER_BITS.fetch(kind.fetch(:base))) - 1]
        end

        # How many times target can occur in a value of kind: 2 stands for
        # "more than once", as under a list.
        def occurrences(name, target, kinds)
          return 1 if name == target

          kind = kinds[name]
          return 0 unless kind

          inner = case kind.fetch(:form)
                  when 'tuple' then kind.fetch(:elements)
                  when 'map' then kind.fetch(:fields).map(&:last)
                  when 'union' then kind.fetch(:cases).flat_map { |item| item.fetch(:fields) }
                  when 'list' then [kind.fetch(:element)]
                  else []
                  end
          count = inner.sum { |item| occurrences(item, target, kinds) }
          count = 2 * count if kind.fetch(:form) == 'list'
          # A union holds one case: the most any one case holds.
          count = kind.fetch(:cases).map { |item| item.fetch(:fields).sum { |field| occurrences(field, target, kinds) } }.max || 0 if kind.fetch(:form) == 'union'
          [count, 2].min
        end

        # The container levels a value of kind takes on the C check's stack: a
        # tuple, list, map or union of tuples takes one, a scalar none.
        def depth(name, kinds)
          kind = kinds[name]
          return 0 unless kind

          inner = case kind.fetch(:form)
                  when 'tuple' then kind.fetch(:elements)
                  when 'map' then kind.fetch(:fields).map(&:last)
                  when 'list' then [kind.fetch(:element)]
                  when 'union'
                    return 0 if kind.fetch(:cases).all? { |item| item.fetch(:fields).empty? }

                    kind.fetch(:cases).flat_map { |item| item.fetch(:fields) }
                  else return 0
                  end
          1 + (inner.map { |item| depth(item, kinds) }.max || 0)
        end
      end
    end
  end
end
