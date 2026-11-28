# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'board_files'
require_relative 'board_log'

module Erx
  # The board walk's decisions (docs/design-bench.md, "The walk"): a pure state machine
  # over what the console gives, from the reboot request to the walk's end. Its input is
  # the queue's bench entries (Plan) and one event at a time; its output is the next
  # State, and once a State has ended no event changes it, so the run's one effect at the
  # end (pointing the link back) happens exactly once.
  #
  # Three deadlines bound the walk, each started at most once per entry and only ever
  # forward: the boot deadline, from the reboot request or an entry's end to the next
  # entry's first naming line; the end deadline, from that line to the entry's done or
  # deadline line, never restarted by the naming lines between; and the return deadline,
  # from the last entry's end to a banner. Every event carries the time it was read and the
  # deadline is checked before the event is, so a board that prints without pause still
  # meets it. A run lasts at most the queue's length times the boot and end deadlines, plus
  # the return's.
  #
  # A typed entry (docs/design-bench.md, "The program rows on the board", "The walk's
  # typed entries") is one whose Plan has steps: the walk types each step once the banner
  # it names is read, the session's command shell's or the Erlang shell's, and asks for
  # the reboot at the run's done form or when a wait's deadline passes, which times the
  # entry out and goes on. Each such wait has its own deadline: the session deadline for
  # each banner and for the run's first naming line, the end deadline for the run's done
  # form. What the run must do, type a line or ask for the reboot, is the state's act,
  # numbered, so the run does each act once. Lines naming the typed entry the walk has just
  # ended, read before the next banner, are that boot's tail: counted to it, read as
  # nothing, and so are lines naming no entry, a name changed on its way. When the reboot's
  # ssh fails, the run says so with a RebootFailed event, and the walk asks for the
  # console's reboot only if no banner, nor the next entry's first naming line, came since
  # the reboot was asked: either shows the board has booted again, and a reboot typed then
  # would end the next entry's boot.
  #
  # Each boot's bytes are held to the byte limit as BoardLog later slices them: a boot's own
  # bytes run to its last naming line, or the end line after it, and the bytes after that go
  # to whichever boot claims them next, the next entry's or, after the last entry, the last's.
  module BoardWalk
    # The deadlines in seconds (docs/design-bench.md, "The walk", item 5), and a typed
    # entry's session deadline, nil for a walk of none.
    Deadlines = Data.define(:boot_seconds, :end_seconds, :return_seconds, :session_seconds) do
      def initialize(boot_seconds:, end_seconds:, return_seconds:, session_seconds: nil) = super
    end
    # The walk's subject: the bench entries' boot names in queue order, the identity each
    # one's set's banner names (BoardFiles::Identity, nil when unknown), the found pair's
    # return identity (nil when unknown), the deadlines, a boot's byte limit, and each
    # entry's steps (SystemBench::Step: after, :session or :erlang, and line), nil for a
    # walk whose entries type nothing.
    Plan = Data.define(:names, :identities, :return_identity, :deadlines, :byte_limit, :steps) do
      def initialize(names:, identities:, return_identity:, deadlines:, byte_limit:, steps: nil) = super

      def typed?(position) = !steps.nil? && !steps.fetch(position).empty?
    end

    # What the console gives, each with the time it was read: a whole line, its text
    # classified by BoardLog.classify (nil for a line the walk does not read) and its bytes
    # with its end; bytes of a line cut at its limit, which the walk only counts; nothing
    # until at; and the console's end or an interruption, ending console_closed or
    # interrupted.
    Line = Data.define(:kept, :bytes, :at)
    Bytes = Data.define(:bytes, :at)
    Quiet = Data.define(:at)
    Stop = Data.define(:ending, :at)
    # The reboot's ssh failed, read at at.
    RebootFailed = Data.define(:at)
    # What the run must do for the walk: type text (kind :type), ask the board to reboot over
    # ssh (:reboot, text nil), or type the console's reboot request (:console_reboot, text
    # nil). number counts the walk's acts from 1, so the run does each once.
    Act = Data.define(:number, :kind, :text)

    # phase is :waiting for the entry at position (the boot deadline), :running the entry
    # at position (the end deadline, or a typed entry's wait's), :returning after the last
    # (the return deadline) or :ended. outcomes holds one BoardFiles outcome or nil (not yet
    # decided) per entry; deadline is the instant the phase's deadline passes; bytes are the
    # current boot's own, pending those read since its last own edge, and open whether an
    # end line is still the current boot's; seen is the identity of a banner read while
    # waiting; ending and returned are set once ended. For typed entries: wait is what the
    # running entry waits for (:session or :erlang, the banner its next step is typed after;
    # :run, the run's first naming line; :done, its done form), typed the steps typed of
    # it, session whether the boot's session banner came since its banner, act the latest
    # act, and tail the position of the ended entry whose boot is still the board's.
    State = Data.define(:phase, :position, :outcomes, :deadline, :bytes, :pending, :open, :seen, :ending, :returned,
                        :wait, :typed, :session, :act, :tail) do
      def ended? = phase == :ended

      # Whether the latest act asked a reboot that no banner, nor the next entry's first
      # naming line, has answered: both clear the tail the reboot set, and a console's
      # reboot asked for it replaces the act.
      def unanswered = !tail.nil? && act&.kind == :reboot
    end

    module_function

    # The walk's state at the reboot request, at.
    def start(plan, at:)
      State.new(phase: :waiting, position: 0, outcomes: Array.new(plan.names.size).freeze,
                deadline: at + plan.deadlines.boot_seconds, bytes: 0, pending: 0, open: false, seen: nil, ending: nil,
                returned: nil, wait: nil, typed: 0, session: false, act: nil, tail: nil)
    end

    # The state after event. A typed entry's deadline passing times it out and the walk
    # goes on, so the event that showed the deadline passed is then read as any other, but
    # a reboot's failure: the entry's end has asked a new reboot, or the walk has ended, so
    # the failure of the one before asks for nothing. So no event makes more than one act.
    def step(plan, state, event)
      return state if state.ended?

      if event.at >= state.deadline
        expired = expire(plan, state, event.at)
        return expired if expired.ended? || ends_with_expiry?(event)

        return step(plan, expired, event)
      end

      case event
      in Stop(ending:) then finish(state, ending)
      in Quiet then state
      in RebootFailed then state.unanswered ? state.with(act: act(state, :console_reboot)) : state
      in Bytes(bytes:) then limited(plan, state.with(pending: state.pending + bytes)) || state.with(pending: state.pending + bytes)
      in Line(kept:, bytes:, at:)
        counted = count(plan, state, kept, bytes)
        limited(plan, counted) || read(plan, counted, kept, at)
      end
    end

    # Whether event says no more than that time has passed once a deadline it showed has
    # passed: a quiet console, or a reboot's failure the expiry has made moot.
    def ends_with_expiry?(event) = event.is_a?(Quiet) || event.is_a?(RebootFailed)

    # The walk file's value of an ended state (BoardFiles::Walk).
    def walk(state, restored:)
      BoardFiles::Walk.new(outcomes: state.outcomes, ending: state.ending, restored: restored, returned: state.returned)
    end

    # What the run says of an ended state, for a person: why the walk ended and what the
    # board needs.
    def said(plan, state)
      case state.ending
      in 'returned' then "the walk ended: every entry was sent; #{returned_said(state.returned)}"
      in 'halted' then "#{BoardFiles::STOPPED_BY.fetch('halted')}; its power needs cycling"
      in 'booted_again' | 'byte_limit' | 'console_closed' | 'interrupted' then BoardFiles::STOPPED_BY.fetch(state.ending)
      in 'end_deadline'
        "the walk ended: entry #{state.position + 1} did not end within the end deadline; the board hangs below " \
          'the bench root, and its power needs cycling'
      in 'boot_deadline' then boot_deadline_said(plan, state)
      end
    end

    # The deadline of the phase has passed, read at at.
    def expire(plan, state, at)
      case state.phase
      in :waiting then finish(state, 'boot_deadline')
      in :running if plan.typed?(state.position) then ended(plan, state, at, outcome: 'timed_out')
      in :running then finish(state, 'end_deadline')
      in :returning then finish(state, 'returned')
      end
    end

    # Counts a line's bytes into the boot they belong to (the module's comment).
    def count(plan, state, kept, bytes)
      claimed = kept&.kind == :naming && kept.name && plan.names.index(kept.name)
      if claimed && ((claimed == state.position && state.phase == :running) || claimed == state.tail)
        state.with(bytes: state.bytes + state.pending + bytes, pending: 0, open: true)
      elsif claimed && state.outcomes[claimed].nil? && claimed >= state.position
        state.with(bytes: state.pending + bytes, pending: 0, open: true)
      elsif kept&.kind == :end && state.open
        state.with(bytes: state.bytes + state.pending + bytes, pending: 0, open: false)
      elsif kept&.kind == :banner || (kept&.kind == :naming && kept.name)
        state.with(pending: state.pending + bytes, open: false)
      else
        state.with(pending: state.pending + bytes)
      end
    end

    # The state ended byte_limit when the boot's bytes passed the limit, or nil. While
    # waiting with the boot before closed, the bytes since are the next boot's alone.
    def limited(plan, state)
      held = state.phase == :waiting && !state.open ? state.pending : state.bytes + state.pending
      finish(state, 'byte_limit') if held > plan.byte_limit
    end

    # What a counted line means for the walk (docs/design-bench.md, "The walk", item 4).
    def read(plan, state, kept, at)
      case kept&.kind
      in :banner then banner(plan, state, kept)
      in :end then kept.form == 'off' ? finish(state, 'halted') : state
      in :naming if kept.name then named(plan, state, plan.names.index(kept.name), kept.form, at)
      in :session then banner_read(plan, state.with(session: true), :session, at)
      in :erlang then banner_read(plan, state, :erlang, at)
      else state
      end
    end

    def banner(plan, state, kept)
      identity = identity(kept)
      case state.phase
      in :waiting then state.with(seen: identity, session: false, tail: nil)
      in :returning then finish(state, 'returned', returned: returned(plan, identity))
      in :running then state
      end
    end

    # A line naming the entry at index (nil for a name of no entry), with its form. While a
    # typed entry runs, a name of no entry is its run's, changed on its way; a line naming
    # the tail's entry, or no entry while the tail is set, is the tail's boot's; each is
    # read as nothing.
    def named(plan, state, index, form, at)
      return state if state.tail && (index.nil? || index == state.tail)
      return state if index.nil? && state.phase == :running && plan.typed?(state.position)
      return finish(state, 'booted_again') if index.nil? || index < state.position || !state.outcomes[index].nil?
      return running_named(plan, state, form, at) if index == state.position && state.phase == :running

      outcomes = state.outcomes.dup
      outcomes[state.position] = 'ended_unseen' if state.phase == :running
      ((state.phase == :running ? state.position + 1 : state.position)...index).each { |skipped| outcomes[skipped] = 'not_run' }
      begun = state.with(phase: :running, position: index, outcomes: outcomes.freeze, deadline: at + plan.deadlines.end_seconds,
                         seen: nil, tail: nil)
      return typed_begun(plan, begun, at) if plan.typed?(index)

      form ? ended(plan, begun, at) : begun
    end

    # A line naming the running entry: a bench entry's done or deadline form ends it; a
    # typed entry's is its run's first naming line, which starts the end deadline, or its
    # run's done form, which ends it, once its last step was typed.
    def running_named(plan, state, form, at)
      return form ? ended(plan, state, at) : state unless plan.typed?(state.position)

      case [state.wait, form]
      in [:run | :done, 'done'] then ended(plan, state, at)
      in [:run, nil] then state.with(wait: :done, deadline: at + plan.deadlines.end_seconds)
      else state
      end
    end

    # A typed entry has begun: its first step is typed now if its boot's session banner
    # came since the boot's banner, or once it comes.
    def typed_begun(plan, state, at)
      waiting = state.with(wait: :session, typed: 0, deadline: at + plan.deadlines.session_seconds)
      state.session ? typed_step(plan, waiting, at) : waiting
    end

    # A banner of kind read: the running typed entry's next step is typed if it waits for it.
    def banner_read(plan, state, kind, at)
      return state unless state.phase == :running && plan.typed?(state.position) && state.wait == kind

      typed_step(plan, state, at)
    end

    # The running typed entry's next step typed: the walk then waits within the session
    # deadline for the banner the step after names, or for the run's first naming line.
    def typed_step(plan, state, at)
      steps = plan.steps.fetch(state.position)
      following = steps[state.typed + 1]
      state.with(act: act(state, :type, steps.fetch(state.typed).line), typed: state.typed + 1,
                 wait: following ? following.after : :run, deadline: at + plan.deadlines.session_seconds)
    end

    def act(state, kind, text = nil) = Act.new(number: (state.act&.number || 0) + 1, kind: kind, text: text)

    # The running entry has ended, with outcome: the boot deadline starts for the next, or
    # the return deadline after the last. A typed entry's boot is the walk's to end: the
    # reboot is asked, and its late lines are the tail until the next banner.
    def ended(plan, state, at, outcome: 'ended')
      outcomes = state.outcomes.dup
      outcomes[state.position] = outcome
      after = plan.typed?(state.position) ? state.with(act: act(state, :reboot), wait: nil, session: false, tail: state.position) : state
      if state.position == plan.names.size - 1
        after.with(phase: :returning, outcomes: outcomes.freeze, deadline: at + plan.deadlines.return_seconds)
      else
        after.with(phase: :waiting, position: state.position + 1, outcomes: outcomes.freeze,
                   deadline: at + plan.deadlines.boot_seconds)
      end
    end

    # The ended state: the running entry stopped, every undecided one not_run.
    def finish(state, ending, returned: BoardFiles::Returned.new(status: 'not_seen'))
      outcomes = state.outcomes.each_with_index.map do |outcome, index|
        next outcome if outcome

        state.phase == :running && index == state.position ? 'stopped' : 'not_run'
      end
      state.with(phase: :ended, outcomes: outcomes.freeze, ending: ending, returned: returned)
    end

    def identity(kept)
      found = BoardLog::BANNER.match(kept.text)
      BoardFiles::Identity.new(build: found[:build], index: found[:index])
    end

    def returned(plan, identity)
      return BoardFiles::Returned.new(status: 'unknown') if plan.return_identity.nil?
      return BoardFiles::Returned.new(status: 'booted') if identity == plan.return_identity

      BoardFiles::Returned.new(status: 'unexpected', identity: identity)
    end

    def returned_said(returned)
      case returned.status
      in 'booted' then 'the board booted the found pair again'
      in 'unexpected' then "the board booted another build, #{returned.identity.build} index #{returned.identity.index}"
      in 'unknown' then "the board booted a build, but the found pair's identity is not known, so not which"
      in 'not_seen' then 'no banner came within the return deadline'
      end
    end

    def boot_deadline_said(plan, state)
      waited = "the walk ended: no line naming entry #{state.position + 1} came within the boot deadline"
      seen = state.seen
      return "#{waited}; no banner came, so the board booted nothing the walk could see" if seen.nil?
      return "#{waited}; its set's banner came, so the board hangs below the bench root, and its power needs cycling" if
        seen == plan.identities[state.position]

      "#{waited}; a banner of another build, #{seen.build} index #{seen.index}, came: the board runs it until it is reset"
    end

    private_class_method :ends_with_expiry?, :expire, :count, :limited, :read, :banner, :named, :running_named, :typed_begun, :banner_read,
                         :typed_step, :act, :ended, :finish, :identity, :returned, :returned_said, :boot_deadline_said
  end
end
