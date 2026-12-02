# frozen_string_literal: true

# Generic message for a run whose container stopped without reporting an error itself, so that no run fails silently.
#
# asap_run scripts report the errors they can detect (bad input, size limits, ...) as displayed_error, with the advice
# that fits their step. This covers only a container that crashed or was killed and printed nothing useful, the same
# way for every step: step-specific advice belongs in the asap_run script, not here.
class CrashedRunMessage
  # 128 + 9 (SIGKILL): what the kernel's out-of-memory killer (or docker kill) leaves as exit status.
  KILLED_EXIT_STATUS = 137
  # GNU time (time_call) writes one of these lines to exec_run_details.log when the command did not succeed.
  GNU_TIME_EXIT_RE = /Command exited with non-zero status (\d+)/.freeze
  GNU_TIME_SIGNAL_RE = /Command terminated by signal (\d+)/.freeze

  # nil for a missing or zero exit status. `what` names the run in the sentence ("Parsing", "The HVG run", ...).
  def self.for(exit_status, what: 'The run')
    return nil if exit_status.nil? || exit_status.to_i.zero?

    status = exit_status.to_i
    if status == KILLED_EXIT_STATUS
      "#{what} was stopped by the system (exit status #{status}), most likely because it ran out of memory."
    else
      "#{what} stopped with exit status #{status} without reporting an error."
    end
  end

  def self.killed?(exit_status)
    exit_status.to_i == KILLED_EXIT_STATUS
  end

  # Exit status recorded by GNU time in exec_run_details.log; nil when the command succeeded or the file is missing.
  def self.exit_status_from_run_details(path)
    return nil unless path.present? && File.exist?(path.to_s)

    text = File.read(path.to_s)
    if (m = text.match(GNU_TIME_EXIT_RE))
      m[1].to_i
    elsif (m = text.match(GNU_TIME_SIGNAL_RE))
      128 + m[1].to_i
    end
  rescue SystemCallError
    nil
  end

  # "The <step label> run", for messages about a pipeline run.
  def self.run_name(run)
    step = run&.step
    label = step&.label.presence || step&.name.presence
    label ? "The #{label} run" : 'The run'
  end
end
