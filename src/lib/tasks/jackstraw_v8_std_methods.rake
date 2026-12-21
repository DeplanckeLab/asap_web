# frozen_string_literal: true

require_relative "../jackstraw_v8_std_methods"

namespace :reference_data do
  desc "Upsert the v8 JackStraw step (after PCA) and its StdMethod (needs asap_run v8.13). Optional VERSION_ID=8 DOCKER_IMAGE_ID="
  task jackstraw_v8_std_methods: :environment do
    version_id = ENV.fetch("VERSION_ID", JackstrawV8StdMethods::VERSION_ID).to_i
    docker_image_id = ENV["DOCKER_IMAGE_ID"].presence&.to_i

    summary = JackstrawV8StdMethods.upsert!(version_id: version_id, docker_image_id: docker_image_id)

    puts "JackStraw v#{version_id}:"
    puts "  created:   #{summary[:created].join(', ').presence || '(none)'}"
    puts "  updated:   #{summary[:updated].join(', ').presence || '(none)'}"
    puts "  unchanged: #{summary[:unchanged].join(', ').presence || '(none)'}"
    puts "  ranks moved down to make room after PCA: #{summary[:ranks_shifted].join(', ')}" if summary[:ranks_shifted].any?
  end
end
