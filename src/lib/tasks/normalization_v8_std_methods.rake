# frozen_string_literal: true

require_relative "../normalization_v8_std_methods"

namespace :reference_data do
  desc "v8 normalization StdMethods: create missing ones; add the SCTransform parameters to its row, keep the rest. Optional VERSION_ID=8 DOCKER_IMAGE_ID=5"
  task normalization_v8_std_methods: :environment do
    version_id = ENV.fetch("VERSION_ID", NormalizationV8StdMethods::VERSION_ID).to_i
    docker_image_id = ENV["DOCKER_IMAGE_ID"].presence&.to_i

    summary = NormalizationV8StdMethods.upsert!(
      version_id: version_id,
      docker_image_id: docker_image_id
    )

    puts "Normalization v#{version_id} std_methods:"
    puts "  created:   #{summary[:created].join(', ').presence || '(none)'}"
    puts "  updated:   #{summary[:updated].join(', ').presence || '(none)'}"
    puts "  unchanged: #{summary[:unchanged].join(', ').presence || '(none)'}"
  end
end
