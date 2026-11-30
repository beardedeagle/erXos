# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
# frozen_string_literal: true

require_relative 'abi_manifest_fixture'

# Additional independent wire fixtures. These deliberately spell physical
# offsets from the format contract and do not use the production encoder.
module AbiErlangFixture
  module_function

  def devices(owners:, devices:)
    original = AbiManifestFixture.valid
    strings = original.byteslice(AbiManifestFixture::STRINGS_AT..-1).dup
    units_offset = AbiManifestFixture::STRINGS_AT
    devices_offset = units_offset + owners * 24
    strings_offset = devices_offset + devices * AbiManifestFixture::DEVICE_ROW
    body = original.byteslice(0, AbiManifestFixture::STRINGS_AT) + "\0".b * (strings_offset - AbiManifestFixture::STRINGS_AT)
    AbiManifestFixture.span(body, 248, units_offset, owners)
    AbiManifestFixture.span(body, 256, devices_offset, devices)
    [*(264..352).step(8), *(384..440).step(8), 472, 480, 488, 496, 504].each { |offset| AbiManifestFixture.span(body, offset, strings_offset, 0) }
    owners.times do |index|
      offset = units_offset + index * 24
      name = "unit#{index}".b
      AbiManifestFixture.span(body, offset, strings.bytesize, name.bytesize)
      strings << name
      AbiManifestFixture.integer(body, offset + 8, 0xffffffff)
      AbiManifestFixture.span(body, offset + 12, devices_offset + index * AbiManifestFixture::DEVICE_ROW, 1)
    end
    devices.times do |index|
      offset = devices_offset + index * AbiManifestFixture::DEVICE_ROW
      AbiManifestFixture.integer(body, offset, 1)
      AbiManifestFixture.integer(body, offset + 4, 2)
      path = "/uart@#{index}".b
      AbiManifestFixture.span(body, offset + 8, strings.bytesize, path.bytesize)
      strings << path
      AbiManifestFixture.span(body, offset + 16, 0, 0)
      compatible = 'arm,pl011'.b
      AbiManifestFixture.span(body, offset + 24, strings.bytesize, compatible.bytesize)
      strings << compatible
      key = "uart#{index}".b
      AbiManifestFixture.span(body, offset + 56, strings.bytesize, key.bytesize)
      AbiManifestFixture.span(body, offset + 96, strings_offset, 0)
      strings << key
    end
    AbiManifestFixture.span(body, 360, strings_offset, strings.bytesize)
    body << strings
    AbiManifestFixture.integer(body, 8, body.bytesize)
    body
  end

  # The valid fixture as a development manifest with one domain (client, kind 1,
  # runtime and release 2), its service (service, interface 1), one facet of that
  # service (access, with fixed limits) and the facet's one parameter (key 1),
  # whose kind, scalar, index and text are the arguments. Header, principal80,
  # domain64, limits160, runtime-limits56, service24, facet80, parameter32, then
  # strings.
  def parameter(kind:, scalar: 0, index: 0, text: ''.b)
    original = AbiManifestFixture.valid
    domain_at = AbiManifestFixture::LIMITS_AT
    limits_at = domain_at + 64
    runtime_at = limits_at + 160
    service_at = runtime_at + 56
    facet_at = service_at + 24
    parameter_at = facet_at + 80
    strings_at = parameter_at + 32
    strings = original.byteslice(AbiManifestFixture::STRINGS_AT..-1) + 'clientserviceaccess'.b + text
    body = original.byteslice(0, domain_at) + "\0".b * (limits_at - domain_at) +
           original.byteslice(AbiManifestFixture::LIMITS_AT, service_at - limits_at) +
           "\0".b * (strings_at - service_at)
    AbiManifestFixture.integer(body, 6, 1, width: 2)
    AbiManifestFixture.span(body, 216, domain_at, 1)
    AbiManifestFixture.span(body, 224, limits_at, 1)
    AbiManifestFixture.span(body, 232, runtime_at, 1)
    [*(240..264).step(8), 472, 480, 488, 496, 504].each { |offset| AbiManifestFixture.span(body, offset, service_at, 0) }
    AbiManifestFixture.span(body, 272, service_at, 1)
    AbiManifestFixture.span(body, 280, facet_at, 1)
    AbiManifestFixture.span(body, 288, parameter_at, 0)
    AbiManifestFixture.span(body, 296, parameter_at, 1)
    (304..352).step(8) { |offset| AbiManifestFixture.span(body, offset, strings_at, 0) }
    AbiManifestFixture.span(body, 360, strings_at, strings.bytesize)
    AbiManifestFixture.span(body, 376, limits_at, 0)
    AbiManifestFixture.span(body, 384, strings_at, 0)
    AbiManifestFixture.span(body, 392, strings_at, 0)
    (400..440).step(8) { |offset| AbiManifestFixture.span(body, offset, strings_at, 0) }

    AbiManifestFixture.span(body, domain_at, 34, 6)
    AbiManifestFixture.integer(body, domain_at + 12, 1)
    AbiManifestFixture.integer(body, domain_at + 20, 2)
    AbiManifestFixture.integer(body, domain_at + 24, 2)
    AbiManifestFixture.integer(body, domain_at + 28, 1)
    AbiManifestFixture.integer(body, domain_at + 40, 1) # restart_period_s: a configured domain's period is a second or more
    AbiManifestFixture.span(body, domain_at + 48, 40, 0)
    AbiManifestFixture.span(body, domain_at + 56, 40, 0)
    AbiManifestFixture.span(body, service_at, 40, 7)
    AbiManifestFixture.integer(body, service_at + 12, 1)
    AbiManifestFixture.span(body, facet_at, 47, 6)
    AbiManifestFixture.span(body, facet_at + 16, parameter_at, 0)
    AbiManifestFixture.span(body, facet_at + 24, parameter_at, 1)
    AbiManifestFixture.integer(body, facet_at + 32, 4096)
    AbiManifestFixture.integer(body, facet_at + 36, 1)
    AbiManifestFixture.integer(body, facet_at + 40, 1000, width: 8)
    AbiManifestFixture.integer(body, facet_at + 48, 1_000_000, width: 8)
    AbiManifestFixture.integer(body, facet_at + 56, 65_536, width: 8)
    AbiManifestFixture.integer(body, facet_at + 64, 4096, width: 8)
    AbiManifestFixture.integer(body, parameter_at, 1)
    AbiManifestFixture.integer(body, parameter_at + 4, kind)
    AbiManifestFixture.integer(body, parameter_at + 8, scalar, width: 8)
    AbiManifestFixture.span(body, parameter_at + 16, 53, text.bytesize) if [4, 5, 9].include?(kind)
    AbiManifestFixture.integer(body, parameter_at + 24, index)
    body << strings
    AbiManifestFixture.integer(body, 8, body.bytesize)
    body
  end
end
