#!/usr/bin/env ruby
# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

# Assembles the website in build/site (see site/README.md) and, with
# --serve, serves it on 127.0.0.1. Exits 0 on success or when the server is
# interrupted, 1 on failure, 2 on a usage error and 130 when a build is
# interrupted.

require 'optparse'
require_relative 'lib/erx/runner'
require_relative 'lib/erx/boot_partition'
require 'tmpdir'
require_relative 'lib/erx/interactive_boot'
require_relative 'lib/erx/output_directory'
require_relative 'lib/erx/site'

root = File.expand_path('..', __dir__)
options = { image: File.join(root, Erx::InteractiveBoot::SITE_DIRECTORY, Erx::ImageRecord::IMAGE), image_record: nil,
            card: File.join(root, 'build/production-image/raspi4b', Erx::BootPartition::IMAGE), card_record: nil,
            out: File.join(root, 'build/site'), v64: nil, serve: nil, source: nil }
card_given = false
parser = OptionParser.new do |flags|
  flags.banner = 'Usage: ruby tools/build_site.rb [--v64 DIR] [--image PATH] [--image-record PATH] [--card PATH] ' \
                 '[--card-record PATH] [--no-card] [--source REF] [--out DIR] [--serve PORT]'
  flags.on('--v64 DIR', "a v64 tree an earlier run built (default: build the fetched, pinned v64 in #{Erx::SiteV64::STAGING})") do |path|
    options[:v64] = File.expand_path(path)
  end
  flags.on('--image PATH', "erXos boot image (default: the website's, which tools/erx boot --without-web builds)") do |path|
    options[:image] = File.expand_path(path)
  end
  flags.on('--image-record PATH', "the image's build record, which its build writes beside it " \
                                  "(default: the image's path with .receipt.json added)") do |path|
    options[:image_record] = File.expand_path(path)
  end
  flags.on('--card PATH', "the Raspberry Pi 4's card (default: the one make pack PLATFORM=raspi4b builds)") do |path|
    options[:card] = File.expand_path(path)
    card_given = true
  end
  flags.on('--card-record PATH', "the card's build record (default: the card's path with .receipt.json added)") do |path|
    options[:card_record] = File.expand_path(path)
    card_given = true
  end
  flags.on('--no-card', 'build the page without the Raspberry Pi 4 section, for a local preview; the site workflow never uses it') do
    options[:no_card] = true
  end
  flags.on('--source REF', 'full commit the image and card were built from, as their records name it (default: this tree\'s HEAD)') do |ref|
    options[:source] = ref
  end
  flags.on('--out DIR', 'output directory (default: build/site)') { |path| options[:out] = File.expand_path(path) }
  flags.on('--serve PORT', Integer, 'serve the result on 127.0.0.1:PORT') { |port| options[:serve] = port }
  flags.on('--help') do
    puts flags
    exit 0
  end
end

begin
  parser.parse!
  raise OptionParser::NeedlessArgument, ARGV.join(' ') unless ARGV.empty?
  raise OptionParser::InvalidOption, '--no-card with --card or --card-record' if options[:no_card] && card_given
rescue OptionParser::ParseError => error
  warn error.message
  warn parser.banner
  exit 2
end

begin
  runner = Erx::Runner.new(owner_root: root, log_dir: File.join(root, 'build/logs'))
  head = Erx::Site.head(root:, runner:)
  status = File.read(runner.run(%W[git -C #{root} status --porcelain], name: 'site-status', deadline: 30).fetch('log'))
  # The book's links into the repository cite HEAD, so the pages must be rendered from HEAD's files.
  raise Erx::Error, "the tree has uncommitted changes; publish the site from a clean tree" unless status.empty?

  ref = options[:source] || head
  source = Erx::Site.source(ref)
  v64 = options[:v64] || Erx::SiteV64.build(root:, runner:)
  disk = Erx::Site.fresh_medium
  card = options[:no_card] ? nil : options.fetch(:card)
  card_record = card && (options[:card_record] || "#{card}.receipt.json")
  image = options.fetch(:image)
  image_record = options[:image_record] || Erx::ImageRecord.path(image)
  book = Dir.mktmpdir('book-parse-') do |scratch|
    Erx::Book.plan(root:, runner:, commit: head, repository: Erx::Site::REPOSITORY, scratch:)
  end
  plan = Erx::Site.inventory(root:, v64:, image:, image_record:, card:, card_record:, source:, disk:, shared_names: book.names)
  manifest = Erx::Site.publish(plan, out: options.fetch(:out), runner:, book:)
  card_summary = manifest[:card] ? "card #{manifest.dig(:card, :compressed_bytes)} bytes compressed" : 'no card'
  puts "Site: #{options.fetch(:out)} (image #{manifest.fetch(:bytes)} bytes, " \
       "#{manifest.fetch(:compressed_bytes)} compressed; disk #{manifest.dig(:disk, :capacity)} bytes, " \
       "#{manifest.dig(:disk, :bytes)} published; " \
       "#{card_summary}; " \
       "source #{source.ref})"
  if options[:serve]
    options[:serving] = true
    Erx::Site.serve(dir: options.fetch(:out), port: options.fetch(:serve))
  end
rescue Erx::Error => error
  Erx::Terminal.puts(error.message)
  exit 1
rescue SystemCallError => error
  Erx::Terminal.puts("build_site: #{error.message}")
  exit 1
rescue Interrupt
  # Stopping the server is the normal end; interrupting a build is not.
  exit(options[:serving] ? 0 : 130)
end
