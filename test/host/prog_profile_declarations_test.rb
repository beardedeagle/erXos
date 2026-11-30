# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/abi'

# The frame protocol declarations the generator refuses (docs/design-abi.md#program-protocol):
# each case adds kinds and a frame to a copy of abi/protocols/prog.txt, and validating the
# ABI must fail with the case's message.
class ProgProfileDeclarationsTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  TABLE = 'abi/protocols/prog.txt'
  ANCHOR = "  frame start to erx_start start\n"
  PROBE = '  frame probe from erx_probe probe'
  NESTED = (2..17).map { |level| "  tuple d#{level} d#{level - 1}" }.join("\n")
  TOTALS = (1..9).map { |n| "  total t#{n} 64\n  text x#{n} max 8 sum t#{n}" }.join("\n")

  CASES = {
    "  tuple d1 fd\n#{NESTED}\n  tuple probe d17" => /kinds nest \d+ deep, past 16/,
    "  tuple probe later\n  tuple later fd" => /unknown kind later/,
    "  union probe\n    case a fd fd\n    case a =b fd" => /two cases are selected by the same arity and leading atoms/,
    "  union probe\n    case a_b fd\n    case a =b" => /two cases share a C name/,
    "  list probe cwd max 2 ascending" => /an ascending list needs an integer or atom key/,
    # A capability is unique, so a list of capabilities is refused as well.
    "  list probe cap max 4" => /a unique kind is never a list's element/,
    "  integer probe u16 in 0 10 refers argv" => /refers names a list whose elements are not tuples/,
    "  integer wide u32 in 0 5000\n  tuple wide_entry wide\n  list wides wide_entry max 4\n  " \
    "integer wide_ref u32 in 0 5000 refers wides\n  tuple probe wides wide_ref" => /ranges over more than 4096 values/,
    "  integer twice u16 in 0 1023 refers fds\n  tuple probe fds fds twice" => /fds can occur twice in one frame/,
    '  integer probe u8 in 5 4' => /MIN above MAX/,
    '  integer probe u8 in 0 256' => /outside 0\.\.255/,
    '  integer probe u16 values 1 1' => /duplicate value/,
    '  text probe max 8 sum nothing' => /sum names no total nothing/,
    "  frame probe2 from erx_prog slot request\n" => /two frames of one direction share a tag and slot form/,
    "  frame probe2 to erx_prog report\n" => /two frames of one direction share a tag and slot form/,
    "  frame probe2 from erx_prog notice\n" => /two frames of one direction share a tag and slot form/,
    '  text probe max 8 length u16' => /describe 9P2000\.L and fail in a frame protocol/,
    "  integer twice u32 unique\n  tuple probe twice" => /a protocol has at most one unique kind/,
    '  text probe max 8 refuse nul slash' => /a frame protocol's text refuses only nul/,
    "  integer probe u16 in 0 1023 refers fds unique\n  tuple probe2 probe\n  frame probe from erx_probe probe2\n" =>
      /a kind is unique or refers, not both/,
    "  union probe\n    case a =b" => /a case without fields has no literal atoms/,
    "  union probe\n    case a writer_state\n  frame probe to erx_probe probe\n" => /union probe's case a holds a capability inside writer_state/,
    "  tuple boxed cap\n  union probe\n    case a boxed\n  frame probe to erx_probe probe\n" =>
      /union probe's case a holds a capability inside boxed/,
    # A capability has one spelling, so the walk cannot miss one written as an integer.
    "  integer cap2 u64 except @cap_null\n  tuple probe cap2" => /an integer excepting cap_null is a capability/,
    "  integer cap2 u64 except 0\n  tuple probe cap2" => /kind cap2: a frame protocol's u64 is a capability/,
    "  integer handle u64\n  tuple probe handle" => /kind handle: a frame protocol's u64 is a capability/,
    "  integer handle u64 in 1 0xffffffffffffffff\n  tuple probe handle" =>
      /kind handle: a frame protocol's u64 is a capability/,
    "  union probe\n    case a pipe_id u64\n  frame probe to erx_probe probe\n" =>
      /kind probe: a frame protocol's u64 is a capability/,
    # An offset is its own declaration: no integer spells its base, it takes no
    # capability's options, and its range is off_t's.
    '  integer probe i64' => /an integer is u8, u16, u32 or u64/,
    "  offset off2 except @cap_null\n  tuple probe off2" => /an offset takes no option but in MIN MAX/,
    "  offset off2 unique\n  tuple probe off2" => /an offset takes no option but in MIN MAX/,
    "  offset off2 in 0 0x8000000000000000\n  tuple probe off2" => /an offset's range lies within/,
    "  offset off2 in -0x8000000000000001 0\n  tuple probe off2" => /an offset's range lies within/,
    "  offset off2 in 5 4\n  tuple probe off2" => /an offset range has MIN above MAX/,
    # The C check compares keys as u64, so an offset, which may be negative, keys no list.
    "  offset off2\n  tuple at off2 fd\n  list probe at max 4 ascending" => /an ascending list needs an integer or atom key/,
    # A time is its own declaration: it takes no range or option, and keys no list.
    "  time t2 in 0 1\n  tuple probe t2" => /a time takes no options/,
    "  time t2 unique\n  tuple probe t2" => /a time takes no options/,
    "  time t2\n  tuple at t2 fd\n  list probe at max 4 ascending" => /an ascending list needs an integer or atom key/,
    # An identity is its own declaration, of base u64 but no capability: it takes no
    # range or option, so it neither excepts cap_null nor is unique as a capability is.
    "  identity id2 except @cap_null\n  tuple probe id2" => /an identity takes no options/,
    "  identity id2 unique\n  tuple probe id2" => /an identity takes no options/,
    "  capability cap2 unique\n  tuple probe cap2" => /a capability takes no options/,
    "  capability cap2\n  tuple probe cap2" => /a protocol has at most one unique kind/,
    "#{TOTALS}\n  tuple probe #{(1..9).map { |n| "x#{n}" }.join(' ')}" => /at most 8 totals/,
    # Each slotted frame to the program is a reply to a slotted frame from it, whose every
    # case names its reply, and only such a request union takes reply lines.
    "  frame probe to erx_probe slot report\n" => /a slotted frame to the program is a reply frame/,
    "  frame probe to erx_probe slot reply notice\n" => /names a slotted frame from the program, not notice/,
    "  frame probe from erx_probe slot reply request\n" => /a reply frame is to the program, on a slot/,
    "  frame access to erx_probe slot reply request\n" => /a reply frame's name names no kind/,
    "  union asks\n    case ask fd\n  frame ask from erx_probe slot asks\n  frame answer to erx_probe slot reply ask\n" =>
      /case ask of asks has no reply line/,
    "  union asks\n    case ask fd\n    reply kill_reply\n    reply kill_reply\n  frame ask from erx_probe slot asks\n" \
    "  frame answer to erx_probe slot reply ask\n" => /a case has at most one reply line/,
    "  union probe\n    case a fd\n    reply kill_reply" => /union probe: only a request union a reply frame answers takes reply lines/,
    "  union probe\n    reply kill_reply\n    case a fd" => /expected case ATOM/,
    "  union probe\n    case a fd\n    reply" => /expected reply KIND/,
    # A reply kind is a union, so the capability walk sees every handle a reply holds.
    "  tuple granted cap fd\n  union asks\n    case ask fd\n    reply granted\n  frame ask from erx_probe slot asks\n" \
    "  frame answer to erx_probe slot reply ask\n" => /case ask's reply granted is no union/,
    "  union asks\n    case ask fd\n    reply cap\n  frame ask from erx_probe slot asks\n" \
    "  frame answer to erx_probe slot reply ask\n" => /case ask's reply cap is no union/,
    "  tuple asks fd\n  frame ask from erx_probe slot asks\n  frame answer to erx_probe slot reply ask\n" =>
      /request ask's kind asks is no union/
  }.freeze

  def test_the_unedited_table_is_valid
    Erx::ABI::Model.validate(Erx::ABI::Sources.read(root: ROOT))
  end

  def test_malformed_frame_declarations_are_refused
    CASES.each do |addition, message|
      # A case that declares its own frame adds no probe frame.
      lines = addition.end_with?("\n") ? addition : "#{addition}\n#{PROBE}\n"
      error = assert_raises(Erx::Error, addition) { validate_with(lines) }
      assert_match(message, error.message, addition)
    end
  end

  private

  def validate_with(lines)
    Dir.mktmpdir('erx-prog-table-') do |root|
      FileUtils.cp_r(File.join(ROOT, 'abi'), root)
      path = File.join(root, TABLE)
      text = File.binread(path)
      raise "no #{ANCHOR.strip} in #{TABLE}" unless text.include?(ANCHOR)

      File.binwrite(path, text.sub(ANCHOR) { "#{lines}#{ANCHOR}" })
      Erx::ABI::Model.validate(Erx::ABI::Sources.read(root: root))
    end
  end
end
