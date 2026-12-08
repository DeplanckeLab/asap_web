# frozen_string_literal: true

namespace :csp do
  # Summarizes the "[CSP]" lines CspReportsController logs (report-only violations), most frequent
  # first, to see which pages and scripts still need work before script-src is enforced.
  #   bin/rails csp:report_summary            # log/<env>.log
  #   LOG=/path/to/file bin/rails csp:report_summary
  desc 'Summarize Content-Security-Policy report-only violations from the log'
  task report_summary: :environment do
    path = ENV['LOG'].presence || Rails.root.join('log', "#{Rails.env}.log").to_s
    abort "Log file not found: #{path}" unless File.exist?(path)

    counts = Hash.new(0)
    File.foreach(path) do |line|
      next unless line.include?('[CSP] ')

      fields = line.split('[CSP] ', 2).last.to_s.scan(/(\w+)=(\S*)/).to_h
      counts[[fields['page'], fields['directive'], fields['blocked']]] += 1
    end

    if counts.empty?
      puts 'No [CSP] reports in the log.'
    else
      puts format('%6s  %-45s %-18s %s', 'count', 'page', 'directive', 'blocked')
      counts.sort_by { |_, n| -n }.first(100).each do |(page, directive, blocked), n|
        puts format('%6d  %-45s %-18s %s', n, page.to_s[0, 45], directive, blocked)
      end
    end
  end
end
