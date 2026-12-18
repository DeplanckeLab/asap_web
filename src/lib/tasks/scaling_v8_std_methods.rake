# frozen_string_literal: true

require_relative '../scaling_v8_std_methods'

namespace :reference_data do
  desc 'Add "Variable features metadata" (--features) to the v8 Scaling StdMethods and fold the Scanpy options'
  task scaling_v8_std_methods: :environment do
    version_id = ENV.fetch('VERSION_ID', ScalingV8StdMethods::VERSION_ID).to_i
    docker_image_id = ENV['DOCKER_IMAGE_ID']
    summary = ScalingV8StdMethods.upsert!(
      version_id: version_id,
      docker_image_id: docker_image_id.presence
    )
    puts summary.inspect
  end
end
