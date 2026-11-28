# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../fixtures/erlang_build'

# Runs test/erlang/erx_wm_tests.erl, erx_wm_rio_tests.erl, erx_wctl_tests.erl and erx_winctl_tests.erl, the EUnit cases
# of the window policies and of the wctl and ctl text (docs/design-display.md, "Verification and
# testing", the window system), against the erx_display application compiled from source
# with warnings as errors on stock's emulator (ERX_ERL and ERX_ERLC, which make check
# supplies). Each property is then run against a copy of a policy with one rule broken,
# which must fail it under the property's name.
class ErxWmTest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  SOURCE_DIRECTORY = 'erlang/apps/erx_display/src'
  TESTS = %w[erx_wm_tests erx_wm_rio_tests erx_wctl_tests erx_winctl_tests].freeze
  DEADLINE = '300'
  # A broken rule: the file, its text, what replaces it, and the property that must fail,
  # by the name the cases raise.
  Mutant = Data.define(:file, :text, :broken, :property)
  MUTANTS = {
    every_window_shown: Mutant.new(file: 'erx_wm_single.erl',
                                   text: 'state := case WindowId of ShownId -> shown; _ -> hidden end}',
                                   broken: 'state := shown}',
                                   property: /more_than_one_shown/),
    every_window_hidden: Mutant.new(file: 'erx_wm_single.erl',
                                    text: 'state := case WindowId of ShownId -> shown; _ -> hidden end}',
                                    broken: 'state := hidden}',
                                    property: /app_window_not_shown/),
    newest_window_shown: Mutant.new(file: 'erx_wm_single.erl',
                                    text: 'Ids -> lists:min(Ids)',
                                    broken: 'Ids -> lists:max(Ids)',
                                    property: /app_window_not_shown/),
    keys_dropped: Mutant.new(file: 'erx_wm_single.erl',
                             text: 'Id -> {{to, Id, Input}, State}',
                             broken: '_Id -> {drop, State}',
                             property: /key_not_delivered/),
    # The single policy shows the newest front window, else the session's oldest: a pick of
    # the oldest front window, one that ignores front and one of the newest window of any
    # grant each fail one property of the exhaustive pick run.
    oldest_front_shown: Mutant.new(file: 'erx_wm_single.erl',
                                   text: 'Front -> lists:max(Front)',
                                   broken: 'Front -> lists:min(Front)',
                                   property: /front_not_newest_shown/),
    front_ignored: Mutant.new(file: 'erx_wm_single.erl',
                              text: '[Id || #{id := Id, front := true} <- Windows]',
                              broken: '[Id || #{id := Id, front := ignored} <- Windows]',
                              property: /front_not_newest_shown/),
    newest_of_any_grant_shown: Mutant.new(file: 'erx_wm_single.erl',
                                          text: '[Id || #{id := Id, front := true} <- Windows]',
                                          broken: '[Id || #{id := Id} <- Windows]',
                                          property: /shown_neither_front_nor_session/),
    # The overlapping policy's keyboard goes only to the user's pick: a client that gains it
    # by its own wctl top, a window that takes it by being made, and a current window that
    # falls back to the topmost shown one when the pick is hidden or ended each fail the
    # exhaustive run, as does a click on another window delivered to it.
    top_picks: Mutant.new(file: 'erx_wm_rio.erl',
                          text: "request(top, Window, Windows, _Screen, State) ->\n    {ok, raise(Window, Windows), State};",
                          broken: 'request(top, #{id := Id} = Window, Windows, _Screen, State) ->' \
                                  "\n    " '{ok, raise(Window, Windows), State#{pick := Id}};',
                          property: /key_not_to_the_pick/),
    new_picks: Mutant.new(file: 'erx_wm_rio.erl',
                          text: 'State#{cascade := (Index + 1) rem ?CASCADE_LENGTH}};',
                          broken: 'State#{cascade := (Index + 1) rem ?CASCADE_LENGTH, pick := maps:get(id, Window)}};',
                          property: /key_not_to_the_pick/),
    topmost_fallback: Mutant.new(file: 'erx_wm_rio.erl',
                                 text: '        {ok, #{state := shown}} -> Pick;' "\n" '        _ -> none',
                                 broken: '        {ok, #{state := shown}} -> Pick;' "\n" \
                                         '        _ -> case erx_wm:shown(Windows) of [#{id := Top} | _] -> Top; ' \
                                         '[] -> none end',
                                 property: /key_not_to_the_pick/),
    click_delivered: Mutant.new(file: 'erx_wm_rio.erl',
                                text: '_Other -> {{windows, raised(Id, Windows)}, State#{pick := Id}}',
                                broken: '_Other -> {{to, Id, Input}, State#{pick := Id}}',
                                property: /click_reached_a_client/),
    # A chosen command is cancelled by Escape and by the right button before it takes effect.
    escape_ignored: Mutant.new(file: 'erx_wm_rio.erl',
                               text: "        {ok, Next} -> {drop, State\#{mode := Next}};\n" \
                                     '        none -> {to_current(Input, Windows, State), State}',
                               broken: '        _ -> {to_current(Input, Windows, State), State}',
                               property: /escape_not_cancelled|mode_diverged,escape,/),
    right_press_names: Mutant.new(file: 'erx_wm_rio.erl',
                                  text: "        {?MENU_BUTTON, {ok, Next}} -> {drop, State\#{mode := Next}};\n",
                                  broken: '',
                                  property: /right_press_not_cancelled/),
    # A move's or resize's release takes effect.
    drag_dropped: Mutant.new(file: 'erx_wm_rio.erl',
                             text: '{swept(Gesture, Id, From, To, Windows, Screen), State#{mode := idle}};',
                             broken: '{drop, State#{mode := idle}};',
                             property: /drag_not_taken/)
  }.freeze

  def test_policy_and_wctl_cases_pass_under_eunit
    output, status = eunit(nil)
    assert status.success?, output
  end

  def test_showing_every_application_window_fails_the_single_property = assert_mutant_fails(:every_window_shown)

  def test_hiding_every_window_fails_the_single_property = assert_mutant_fails(:every_window_hidden)

  def test_showing_the_newest_window_fails_the_single_property = assert_mutant_fails(:newest_window_shown)

  def test_dropped_keys_fail_the_delivery_property = assert_mutant_fails(:keys_dropped)

  def test_showing_the_oldest_front_window_fails_the_pick_run = assert_mutant_fails(:oldest_front_shown)

  def test_a_pick_that_ignores_front_fails_the_pick_run = assert_mutant_fails(:front_ignored)

  def test_showing_the_newest_window_of_any_grant_fails_the_pick_run = assert_mutant_fails(:newest_of_any_grant_shown)

  def test_a_pick_by_wctl_top_fails_the_overlapping_keyboard_run = assert_mutant_fails(:top_picks)

  def test_a_pick_of_each_new_window_fails_the_overlapping_keyboard_run = assert_mutant_fails(:new_picks)

  def test_the_topmost_shown_window_as_fallback_fails_the_overlapping_keyboard_run =
    assert_mutant_fails(:topmost_fallback)

  def test_a_selecting_click_delivered_fails_the_overlapping_keyboard_run = assert_mutant_fails(:click_delivered)

  def test_escape_that_does_not_cancel_a_command_fails_the_overlapping_run = assert_mutant_fails(:escape_ignored)

  def test_a_right_press_that_names_a_window_fails_the_overlapping_run = assert_mutant_fails(:right_press_names)

  def test_a_move_whose_release_does_nothing_fails_the_overlapping_run = assert_mutant_fails(:drag_dropped)

  private

  def assert_mutant_fails(name)
    mutant = MUTANTS.fetch(name)
    output, status = eunit(mutant)
    refute status.success?, output
    assert_match mutant.property, output
  end

  # Compiles the application, with the mutant's file edited when there is one, and the
  # cases into a directory of its own, and runs the cases.
  def eunit(mutant)
    Dir.mktmpdir('erx-wm-test') do |work|
      replaced = mutant ? { "#{SOURCE_DIRECTORY}/#{mutant.file}" => edited(mutant) } : {}
      ErlangBuild.compile(work, applications: %w[erx_display], tests: TESTS.map { |name| "test/erlang/#{name}.erl" },
                          replaced: replaced)
      ErlangBuild.capture_eunit('gtimeout', '-k', '10', DEADLINE, ENV.fetch('ERX_ERL'), '-noshell', '-pa', work, '-eval',
                                ErlangBuild.eunit_eval("[#{TESTS.join(', ')}]"),
                                chdir: work, stdin_data: '')
    end
  end

  def edited(mutant)
    path = File.join(ROOT, SOURCE_DIRECTORY, mutant.file)
    source = File.binread(path)
    raise "#{path} no longer holds #{mutant.text.inspect}" unless source.include?(mutant.text)

    source.sub(mutant.text, mutant.broken)
  end
end
