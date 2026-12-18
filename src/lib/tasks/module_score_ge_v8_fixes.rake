# frozen_string_literal: true

require_relative "../module_score_ge_v8_fixes"

namespace :reference_data do
  desc "v8 Module score and Gene enrichment form fixes, edgeR TMM bulk only (patch only: sets the listed keys, keeps the rest). Optional VERSION_ID=8"
  task module_score_ge_v8_fixes: :environment do
    version_id = ENV.fetch("VERSION_ID", ModuleScoreGeV8Fixes::VERSION_ID).to_i
    summary = ModuleScoreGeV8Fixes.upsert!(version_id: version_id)

    puts "Module score / Gene enrichment v#{version_id} fixes:"
    puts "  updated:   #{summary[:updated].join('; ').presence || '(none)'}"
    puts "  unchanged: #{summary[:unchanged].join(', ').presence || '(none)'}"
    puts "  missing:   #{summary[:missing].join(', ')}" if summary[:missing].any?
  end
end
