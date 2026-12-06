# frozen_string_literal: true

require "prism"

module Tools
  module Mutation
    NIL_INITIALIZER = "the deleted line sets an instance variable to nil or false where the object is built, and an unset instance variable reads nil, which every reader treats the same"
    ONE_ROW = "the query returns one row, so the first row is the last"
    ROUND_MEMORY = "the end of a round clears the walks and the snapshot of running jobs to release their memory. The next round clears them again before it reads, so no result depends on it"

    LOCK_FREE_READ = "the read before the lock is a shortcut. The locked branch returns the same object"
    START_CHECK = "the check before the lock is a shortcut that the locked check repeats, and callers read the result of start as true or not true"
    ESCAPE_BOUND = "U+0100 and U+10000 are letters, so no character at either bound reaches the escape"

    VERDICTS = [
      {file: "configuration", method: %w[buffer dispatcher requests], kind: "logical_right", verdict: "equivalent", reason: LOCK_FREE_READ},
      {file: "hirefire", method: "configuration", kind: "logical_right", verdict: "equivalent", reason: LOCK_FREE_READ},
      {file: "dispatcher", method: "start", kind: %w[return_nil], verdict: "equivalent", reason: START_CHECK},
      {file: "dispatcher", method: "start", kind: "condition_false", original: "healthy?", verdict: "equivalent", reason: START_CHECK},
      {file: "dispatcher", method: "start", kind: "logical_left", original: "@stopping || healthy?", verdict: "accepted",
       reason: "the health check under the lock closes the race between two starts that both passed the first check. A test cannot stage that race without holding the lock of the dispatcher from outside"},
      {file: "dispatcher", method: "stop", kind: "return_nil", verdict: "equivalent", reason: "callers read the result of stop as true or not true"},
      {file: "dispatcher", method: "stop", kind: "delete_statement", original: "@session = nil", verdict: "accepted",
       reason: "taking the session under the lock closes the race between two stops that both passed the check. A test cannot stage that race without holding the lock of the dispatcher from outside"},
      {file: "dispatcher", method: "abandon_inherited_state!", kind: "delete_statement", original: "@session = nil", verdict: "equivalent",
       reason: "a halted session is not live, so every reader treats it as no session, and the next start replaces it"},
      {file: "dispatcher", method: "start", kind: "delete_statement", original: "@retired = nil", verdict: "accepted",
       reason: "the line only lets go of the stopped session, which a start reads only while there is no session, and both steps that drop a session set it again"},
      {file: "dispatcher", method: "abandon_inherited_state!", kind: "delete_statement", original: "@retired = nil", verdict: "accepted",
       reason: "the line only lets go of the session that the parent stopped, whose sample thread did not survive the fork, so the next start waits for nothing either way"},
      {file: "dispatcher/session", method: "initialize", kind: "boolean", original: "false", verdict: "equivalent",
       reason: "the handoff flag is read only after a halt, and a halt sets it"},
      {file: "dispatcher/session", method: "alive?", kind: "logical_right", verdict: "accepted",
       reason: "a halted session whose thread has not ended yet is not alive. The dispatcher drops a session in the same step that halts it, so no test reaches that state"},
      {file: "hirefire", method: "handoffs_settled?", kind: "return_nil", verdict: "equivalent", reason: "the watch loop runs until the answer is true, and nil is as untrue as false"},
      {file: "dispatcher/session", method: "encode", kind: "logical_left", verdict: "equivalent",
       reason: "without a trace the second encoding gives the same body, so the check for a trace only saves that work"},
      {file: "dispatcher/session", method: "build_payload", kind: "condition_true", original: "liveness", verdict: "equivalent",
       reason: "a payload without liveness leaves open_until unread, so the check only saves a read of the request slots"},
      {file: "fork_guard", method: "(top level)", kind: "operator", original: "<", replacement: "<=", verdict: "accepted",
       reason: "the two differ only on Ruby 3.4.0, which keeps a fork out of a name lookup itself, so there the guard would only make a fork wait for a connection"},
      {file: "fork_guard", method: "hold", kind: "logical_left", original: "!active? || LOCK.owned?", verdict: "equivalent",
       reason: "a thread that holds the lock gets a ThreadError when it locks again, and the rescue runs the block without the lock as well"},
      {file: "lease", method: %w[initialize apply_demote], kind: "integer", original: /\A[01]\z/, verdict: "equivalent",
       reason: "the epoch only has to differ after a demote, so its first value and the size of its step are free"},
      {file: "lease", method: "revoke", kind: "condition_true", verdict: "equivalent",
       reason: "one thread makes the lease requests, so an epoch that moved during a request means a demote, which cleared the grant already"},
      {file: "macro/solid_queue", method: "scheduled_latency", kind: "drop_call", verdict: "equivalent",
       reason: "the smallest scheduled time of a queue is the oldest due one whenever one is due, and a smallest time in the future is clamped to zero"},
      {method: "initialize", kind: "delete_statement", original: /\A@\w+ = (nil|false)\z/, verdict: "equivalent", reason: NIL_INITIALIZER},
      {file: "macro/que", kind: "method_swap", original: "first", verdict: "equivalent", reason: ONE_ROW},
      {file: "macro/helpers/good_job", method: "good_job_class", kind: "condition_true", verdict: "accepted",
       reason: "Good Job 3 answers every query of the macro the same through GoodJob::Job and GoodJob::Execution, so no test can tell them apart. The switch follows the Good Job upgrade guide"},
      {file: "macro/good_job", method: "job_queue_size", kind: "condition_true", original: "paused", verdict: "equivalent",
       reason: "without a pause the interrupted and the working jobs split the started jobs between them, so their two counts add up to the count of started jobs"},
      {file: "macro/good_job", method: "paused?", kind: "return_nil", original: "false", verdict: "equivalent",
       reason: "every caller tests the truth of the answer, so nil and false read the same"},
      {file: "macro/good_job", method: "pauses_supported?", kind: %w[logical_swap logical_left logical_right], verdict: "equivalent",
       reason: "Good Job 4.8 brought the pause setting and the scope that leaves paused jobs out together, so every release has both or neither"},
      {file: "macro/queue_classic", method: "query_one", kind: "condition_true", original: "binds.any?", verdict: "equivalent",
       reason: "without binds, sanitize_sql_array returns the statement as it is"},
      {file: "macro/resque", method: "heartbeat_expired?", kind: "return_nil", verdict: "equivalent",
       reason: "the caller is a reject block, which treats nil and false the same"},
      {file: "macro/resque", method: "heartbeat_expired?", kind: "operator", original: ">", verdict: "accepted",
       reason: "the age of a heartbeat is whole seconds against the clock of Redis. A test cannot hold a heartbeat at exactly the prune interval without replacing the Redis client, and one second of a five minute interval does not change which workers count"},
      {file: "macro/sidekiq/due_cache", method: "begin_sample!", kind: "integer", original: "1", verdict: "equivalent",
       reason: "the round number only has to differ from the one before, and a step of two does that as well"},
      {file: "macro/sidekiq/due_cache", method: "end_sample!", kind: "delete_statement", original: /\A@(caches|working) = \{\}\z/, verdict: "accepted", reason: ROUND_MEMORY},
      {file: "macro/sidekiq/due_cache", method: "first_due_age", kind: "method_swap", original: "first", verdict: "equivalent",
       reason: "ZRANGE 0 0 returns one member, so the first is the last"},
      {file: "macro/sidekiq/due_cache", method: "first_due_age", kind: "operator", original: "<=", verdict: "equivalent",
       reason: "a member that is due at this very moment has an age of zero, which is also the answer for a member that is not due"},
      {file: "macro/sidekiq/due_cache", method: "(top level)", kind: "integer", original: "0", verdict: "equivalent",
       reason: "the round counter only has to rise, so its first value is free"},
      {file: "macro/sidekiq/due_cache", method: "(top level)", kind: "delete_statement", original: /\A@(round = nil|caches = \{\}|working = \{\})\z/, verdict: "equivalent",
       reason: "an unset round reads nil, which means no round. The other two are read only inside a round, and the start of a round sets them"},
      {file: "macro/sidekiq/due_cache", method: "working_map_size", kind: %w[condition_false delete_statement], original: /\A(processes\.empty\?|next 0)\z/, verdict: "equivalent",
       reason: "without processes the pipeline sends nothing and answers an empty list, whose sum is zero as well"},
      {file: "macro/sidekiq/due_cache", method: "working_map_size", kind: "integer", original: "0", verdict: "equivalent",
       reason: "the size is only compared to a budget of 20,000 members, and zero and one are both below it"},
      {file: "macro/solid_queue", method: "matching", kind: "condition_false", original: "queues.empty?", verdict: "equivalent",
       reason: "without queues there are no conditions, and where with nil leaves the relation as it is"},
      {file: "macro/solid_queue", method: "matching", kind: "condition_true", original: "names.any?", verdict: "equivalent",
       reason: "an IN without names matches no row, so an OR with it changes nothing"},
      {file: "macro/solid_queue", method: "waiting", kind: "condition_false", original: "paused.empty?", verdict: "equivalent",
       reason: "a NOT IN without paused queues matches every row"},
      {file: "macro/solid_queue", method: "claimed_size", kind: "condition_false", original: "queues.empty?", verdict: "equivalent",
       reason: "the schema of Solid Queue ties every claimed execution to its job by a foreign key, so the join to the jobs drops no row"},
      {file: "macro/resque", method: "raise_if_walk_budget_exceeded!", kind: "integer", original: "0", verdict: "equivalent",
       reason: "the default serves the delayed walk, which has only a time budget. Zero jobs and one job are both below the job budget"},
      {file: "middleware", method: "present_header", kind: "condition_false", original: "value.nil?", verdict: "equivalent",
       reason: "a header that is not set strips to an empty string, which the next line answers with nil as well. The early return saves a string on the request path"},
      {file: "middleware", method: "calculate_request_queue_time", kind: "float", original: "1e17", verdict: "equivalent",
       reason: "one more than 1e17 is the same float, so the change changes nothing"},
      {file: "log", method: "safe", kind: "condition_true", verdict: "equivalent",
       reason: "a logger without the method raises NoMethodError, and the rescue of the method answers nil as well"},
      {file: "log", method: "escape", kind: "operator", original: "<", replacement: "<=", verdict: "equivalent", reason: ESCAPE_BOUND},
      {file: "log", method: "escape", kind: "integer", original: /\A0x(100|10000)\z/, verdict: "equivalent", reason: ESCAPE_BOUND},
      {file: "requests", method: "capacity", kind: "condition_true", original: "config.respond_to?(:options)", verdict: "equivalent",
       reason: "a configuration without the method raises NoMethodError, and the rescue of the method answers nil as well"},
      {file: "requests", method: %w[initialize reinit_after_fork], kind: "integer", original: "0", verdict: "equivalent",
       reason: "the highest count is read only after a start has set a capacity, and a start raises it to one at least"},
      {file: "requests", method: "start", kind: "operator", original: ">", replacement: ">=", verdict: "equivalent",
       reason: "when the two counts are equal the assignment writes the value that is already there"},
      {file: "requests", method: "finish", kind: "delete_statement", original: "@open_second = Time.now.to_i", verdict: "equivalent",
       reason: "a finish leaves a slot free, so the second is not read before the next start sets it"},
      {file: "requests", method: "reinit_after_fork", kind: "delete_statement", original: "@capacity = nil", verdict: "equivalent",
       reason: "the capacity is a positive count or unknown, so a process with no request running is not full, and the next start sets the capacity"},
      {file: "requests", method: "reinit_after_fork", kind: "delete_statement", original: "@open_second = nil", verdict: "equivalent",
       reason: "the second is read only while every slot is taken, which takes a start, and a start sets it"},
      {file: "plan/entry", method: "problem", kind: "condition_false", original: "defined?(@problem)", verdict: "equivalent",
       reason: "without the memo the verdict of the entry is worked out again from the same values, with the same result"},
      {file: "source/cpu/usage", method: "stat_ticks", kind: "integer", original: "1", verdict: "equivalent",
       reason: "the character after the closing parenthesis is a space, and split drops leading spaces"}
    ].freeze

    class MethodRanges < Prism::Visitor
      attr_reader :ranges

      def initialize
        super
        @ranges = []
      end

      def visit_def_node(node)
        @ranges << [node.location.start_line, node.location.end_line, node.name.to_s]
        super
      end
    end

    RANGES = Hash.new do |ranges, path|
      visitor = MethodRanges.new
      visitor.visit(Prism.parse_file(path).value)
      ranges[path] = visitor.ranges
    end

    def self.enclosing_method(root, file, line)
      range = RANGES[File.join(root, file)].select { |first, last, _| line.between?(first, last) }.min_by { |first, last, _| last - first }
      range ? range[2] : "(top level)"
    end

    def self.verdict_index(root, file:, line:, kind:, original:, replacement:)
      name = enclosing_method(root, file, line)
      first = original.lines.first.to_s.strip
      VERDICTS.index do |rule|
        (rule[:file].nil? || file == "lib/hirefire/#{rule[:file]}.rb" || file == rule[:file]) &&
          (rule[:method].nil? || Array(rule[:method]).include?(name)) &&
          (rule[:kind].nil? || Array(rule[:kind]).include?(kind)) &&
          (rule[:original].nil? || rule[:original] === first) &&
          (rule[:replacement].nil? || rule[:replacement] === replacement.lines.first.to_s.strip)
      end
    end
  end
end
