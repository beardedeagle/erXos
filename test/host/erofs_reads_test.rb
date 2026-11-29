# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../../tools/lib/erx/checks'
require_relative '../../tools/lib/erx/erofs_reads'

# The chokepoint that the EROFS reader reaches an image only through
# erx_verity:read/3 and that no other module reaches erx_verity's store
# (docs/design-storage.md, invariant E1): the tree passes, and each seeded way
# around the funnel fails, and so does an open of an image by any module but
# a mounter by its own open, the block service's and the reader's included.
class ErofsReadsTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  READER = 'otp/erts/preloaded/src/erx_erofs.erl'
  SERVICE = 'erlang/apps/erx_files/src/seeded.erl'
  NS = 'erlang/apps/erx/src/erx_ns.erl'
  BLOCK = 'erlang/apps/erx_blk/src/erx_blk_service.erl'
  SYSTEM = 'erlang/apps/erx_storage/src/erx_storage_system.erl'

  def lines_of(files) = Erx::ErofsReads.violations(files).map { |violation| [violation.path, violation.line] }

  def test_the_tree_passes_and_the_reader_uses_the_funnel
    paths = Erx::ErofsReads::SCOPE.flat_map { |glob| Dir.glob(glob, base: ROOT) }
    files = paths.to_h { |path| [path, File.binread(File.join(ROOT, path))] }
    assert_empty Erx::ErofsReads.violations(files).map(&:to_s)
    assert_match(/erx_verity:read\(Image, First, Count\)/, files.fetch(READER))
  end

  def test_another_module_naming_the_funnel_fails
    text = "f(I) -> erx_verity:read(I, 0, 1).\ng() -> 'erx_verity'.\nh() -> \"erx_verity\".\n" \
           "i(P) -> {erx_verity, P, 0, 1, unchecked}.\nj(P) -> #erx_verity{pid = P}.\n"
    assert_equal (1..5).map { |line| [SERVICE, line] }, lines_of(SERVICE => text)
  end

  def test_the_reader_may_only_read_through_the_funnel
    assert_empty lines_of(READER => "f(I) -> erx_verity:read(I, 0, 1).\n-type t() :: erx_verity:image().\n")
    text = "f(I) -> erx_verity:check(I, 1).\ng(I) -> erx_verity:close(I).\n"
    assert_equal [[READER, 1], [READER, 2]], lines_of(READER => text)
  end

  def test_the_reader_calls_no_module_that_reaches_state
    text = "f(I) -> persistent_term:get(I).\ng(I) -> 'ets':lookup(t, I).\nh(M, I) -> M:read(I).\n" \
           "i(I) -> apply(persistent_term, get, [I]).\nj() -> fun file:read_file/1.\nk() -> ?MODULE:f(1).\nl() -> lists:seq(1, 2).\n"
    assert_equal (1..7).map { |line| [READER, line] }, lines_of(READER => text)
  end

  def test_comments_strings_and_binaries_in_the_reader_pass
    text = "%% persistent_term:get(x)\nf(<<V:16/little, _/binary>>) -> \"file:read(x)\", binary:at(<<1>>, V).\n" \
           "g() -> try ok catch throw:{x, Y} -> Y end.\nh() -> \#{a := b} = \#{a => b}.\n"
    assert_empty lines_of(READER => text)
  end

  # Each mounter opens an image in erx_verity by its one open: erx_storage_system the
  # `system` window by open(, erx_ns the fid of its app mount by open_file(. So erx_ns
  # passes with open_file( and fails with open(, erx_storage_system the other way
  # round, and an open of either form by the block service, the reader or any other
  # module, a fun of it and a read by a mounter fail; a mount by any module passes.
  def test_only_the_system_backend_opens_an_image
    open = "f(W) -> erx_verity:open(W, T).\n"
    assert_empty lines_of(SYSTEM => "#{open}g(W) -> 'erx_verity':'open'(W, T).\n")
    assert_equal [[SYSTEM, 1], [SYSTEM, 2]],
                 lines_of(SYSTEM => "f(I) -> erx_verity:read(I, 0, 1).\ng() -> fun erx_verity:open/2.\n")
    [SERVICE, NS, BLOCK].each { |path| assert_equal [[path, 1]], lines_of(path => open) }
    open_file = "f(G, F, L) -> erx_verity:open_file(G, F, L).\n"
    assert_empty lines_of(NS => "#{open_file}g(G, F, L) -> 'erx_verity':'open_file'(G, F, L).\n")
    [SERVICE, SYSTEM, BLOCK, READER].each { |path| assert_equal [[path, 1]], lines_of(path => open_file) }
    assert_equal [[NS, 1]], lines_of(NS => "g() -> fun erx_verity:open_file/3.\n")
    text = "#{open}g(W) -> 'erx_verity':'open'(W, T).\nh() -> fun erx_verity:open/2.\n" \
           "-type t() :: erx_verity:tree().\n"
    assert_equal [[READER, 1], [READER, 2], [READER, 3], [READER, 4]], lines_of(READER => text)
    assert_empty lines_of(SERVICE => "f(I) -> erx_erofs:mount(I, fun log/1).\ng() -> fun erx_erofs:mount/2.\n")
  end

  def test_the_funnel_itself_and_files_outside_the_scope_pass
    call = "f(I) -> persistent_term:get(I), erx_verity:read(I, 0, 1).\n"
    assert_empty lines_of('otp/erts/preloaded/src/erx_verity.erl' => call, 'test/erlang/seeded_tests.erl' => call)
  end

  # Only the decoder and the media domain's frontend name the decoder's source entry,
  # however it is reached: erx_ns calling it fails, and so does a fun of it, an apply
  # with literal names and a quoted atom, in any module but those two.
  def test_only_the_decoder_and_the_frontend_mount_a_source
    text = "f(S) -> erx_erofs:mount_source(S, fun log/1).\ng() -> fun erx_erofs:mount_source/2.\n" \
           "h(S) -> apply(erx_erofs, mount_source, [S, fun log/1]).\ni() -> 'mount_source'.\n"
    [NS, SERVICE, SYSTEM].each { |path| assert_equal (1..4).map { |line| [path, line] }, lines_of(path => text) }
    frontend = 'erlang/apps/erx_media/src/erx_media_erofs.erl'
    assert_empty lines_of(frontend => "f(S) -> erx_erofs:mount_source(S, fun log/1).\n")
    assert_empty lines_of(READER => "mount(I, L) -> mount_source(fun(F, C) -> erx_verity:read(I, F, C) end, L).\n")
    assert_empty lines_of(NS => "%% erx_erofs:mount_source/2\nf() -> \"mount_source\".\n")
  end

  # The funnel has no unchecked form: restoring it fails the check.
  def test_an_unchecked_form_in_the_funnel_fails
    funnel = 'otp/erts/preloaded/src/erx_verity.erl'
    text = "opened(S, B, unchecked) -> ok.\n-type tree() :: layout() | 'unchecked'.\n"
    assert_equal [[funnel, 1], [funnel, 2]], lines_of(funnel => text)
    assert_empty lines_of(funnel => "%% unchecked\nf() -> \"unchecked\".\n")
  end

  # The source check runs the rule over the files git lists, OTP's included.
  def test_the_source_check_refuses_a_seeded_violation
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, File.dirname(READER)))
      File.write(File.join(root, READER), "f(I) -> persistent_term:get(I).\n")
      checks = Erx::Checks.new(root: root, runner: nil)
      error = assert_raises(Erx::Error) { checks.send(:check_erofs_reads, [READER, 'README.md']) }
      assert_match "#{READER}:1", error.message
    end
  end
end
