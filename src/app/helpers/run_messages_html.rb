# frozen_string_literal: true

# HTML for run warnings and errors shown in result cards (rendered with raw). The messages come from
# pipeline output, which can echo user data (metadata names, file content): escape every value.
module RunMessagesHtml
  module_function

  def warnings(list)
    Array(list).map do |e|
      if e.is_a?(Hash)
        name = ERB::Util.html_escape(e['name'])
        title = ERB::Util.html_escape("#{e['name']}. #{e['description']}")
        "<p class='text-warning text-truncate' title=\"#{title}\">#{name}</p>"
      else
        text = ERB::Util.html_escape(e)
        "<p class='text-warning text-truncate' title=\"#{text}\">#{text}</p>"
      end
    end.join(' ')
  end

  # help_path: link shown next to out-of-memory errors.
  def errors(list, help_path:)
    Array(list).map do |e|
      help = e.to_s.match?(/Probably out of RAM|Not enough memory|ran out of memory/) ? "<a href='#{ERB::Util.html_escape(help_path)}'>Help</a>" : ''
      text = ERB::Util.html_escape(e)
      "<p class='text-danger text-truncate' title=\"#{text}\">#{text} <small>#{help}</small></p>"
    end.join(' ')
  end
end
