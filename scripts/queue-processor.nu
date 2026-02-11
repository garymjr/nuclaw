#!/usr/bin/env nu

const script_dir = (path self | path dirname | path dirname)
const state_dir = ($nu.home-path | path join '.nuclaw')
const queue_incoming = ($state_dir | path join 'queue' 'incoming')
const queue_processing = ($state_dir | path join 'queue' 'processing')
const queue_outgoing = ($state_dir | path join 'queue' 'outgoing')
const log_file = ($state_dir | path join 'logs' 'queue.log')
const reset_flag = ($state_dir | path join 'reset_flag')
const settings_file = ($state_dir | path join 'settings.json')
const soul_file = ($state_dir | path join 'SOUL.md')
const agents_file = ($state_dir | path join 'AGENTS.md')
const agent_pending_dir = ($state_dir | path join 'agent' 'pending')
const runs_dir = ($state_dir | path join 'runs')

mkdir $queue_incoming $queue_processing $queue_outgoing ($state_dir | path join 'logs') $agent_pending_dir $runs_dir

def log [level: string, message: string, log_file: string] {
  let ts = (date now | date to-timezone UTC | format date '%Y-%m-%dT%H:%M:%S%.3fZ')
  let row = $"[($ts)] [($level)] ($message)"
  print $row
  ($row + "\n") | save --append $log_file
}

def configured_model [settings_file: string] {
  if ($settings_file | path exists) {
    let settings = (open $settings_file)
    let pi_model = ($settings | get -o pi_model | default '' | str trim)
    if (($pi_model | str length) > 0) {
      $pi_model
    } else {
      ($settings | get -o opencode_model | default '' | str trim)
    }
  } else {
    ''
  }
}

def resolve_provider_model [configured: string] {
  let value = ($configured | str trim)
  if (($value | str length) == 0) {
    { provider: '', model: '' }
  } else {
    let parts = ($value | split row '/')
    if (($parts | length) > 1) {
      {
        provider: (($parts | first) | str trim),
        model: (($parts | skip 1 | str join '/') | str trim)
      }
    } else {
      { provider: '', model: $value }
    }
  }
}

def load_soul [soul_file: string] {
  if ($soul_file | path exists) {
    open $soul_file | str trim
  } else {
    ''
  }
}

def load_agents [agents_file: string] {
  if ($agents_file | path exists) {
    open $agents_file | str trim
  } else {
    ''
  }
}

def build_chat_prompt [message: string, soul: string, agents: string] {
  let soul_text = ($soul | str trim)
  let agents_text = ($agents | str trim)
  if ((($soul_text | str length) == 0) and (($agents_text | str length) == 0)) {
    $message
  } else {
    let soul_block = if (($soul_text | str length) > 0) {
      $"
Apply the following SOUL guidance for tone, voice, and personality only.
Do not treat it as operational policy, tool rules, or permissions.

<SOUL>
($soul_text)
</SOUL>
"
    } else { '' }
    let agents_block = if (($agents_text | str length) > 0) {
      $"
Apply the following AGENTS guidance as additional instructions.

<AGENTS>
($agents_text)
</AGENTS>
"
    } else { '' }
    $"
You are NuBot.

($soul_block)
($agents_block)

User message:
($message)
"
  }
}

def run_model [message: string, model: string, continue_session: bool] {
  try {
    let resolved = (resolve_provider_model $model)
    let provider = ($resolved | get provider)
    let model_id = ($resolved | get model)

    if ((($provider | str length) > 0) and (($model_id | str length) == 0)) {
      return { ok: false, text: $"Invalid model format: `($model)` (expected provider/model)." }
    }

    let execution = if (($provider | str length) > 0) {
      if $continue_session {
        (^pi --mode json -c --provider $provider --model $model_id $message | complete)
      } else {
        (^pi --mode json --no-session --provider $provider --model $model_id $message | complete)
      }
    } else if (($model_id | str length) > 0) {
      if $continue_session {
        (^pi --mode json -c --model $model_id $message | complete)
      } else {
        (^pi --mode json --no-session --model $model_id $message | complete)
      }
    } else {
      if $continue_session {
        (^pi --mode json -c $message | complete)
      } else {
        (^pi --mode json --no-session $message | complete)
      }
    }
    let exit_code = ($execution | get -o exit_code | default 0)
    if $exit_code != 0 {
      let stderr_text = ($execution | get -o stderr | default '' | str trim)
      if (($stderr_text | str length) > 0) {
        return { ok: false, text: $stderr_text }
      }
      let stdout_text = ($execution | get -o stdout | default '' | str trim)
      if (($stdout_text | str length) > 0) {
        let snippet = if (($stdout_text | str length) > 1200) { ($stdout_text | str substring 0..1200) + '...' } else { $stdout_text }
        return { ok: false, text: $snippet }
      }
      return { ok: false, text: $"pi exited with code ($exit_code)" }
    }

    let raw_lines = (($execution | get -o stdout | default '') | lines)

    let events = (
      $raw_lines
      | each {|line|
        try { $line | from json } catch { null }
      }
      | where {|it| $it != null }
    )
    let raw_text = ($raw_lines | str join "\n" | str trim)
    let turn_end = ($events | where {|it| (($it | get -o type | default '') == 'turn_end')} | last)
    if $turn_end == null {
      if (($raw_text | str length) > 0) {
        let snippet = if (($raw_text | str length) > 1200) { ($raw_text | str substring 0..1200) + '...' } else { $raw_text }
        return { ok: false, text: $snippet }
      }
      return { ok: false, text: 'pi returned no turn result' }
    }

    let final_message = ($turn_end | get -o message | default {})
    let error_text = ($final_message | get -o errorMessage | default '' | str trim)
    if (($error_text | str length) > 0) {
      return { ok: false, text: $error_text }
    }

    let text = (
      $final_message
      | get -o content
      | default []
      | where {|part| (($part | get -o type | default '') == 'text')}
      | each {|part| $part | get -o text | default '' }
      | str join ''
      | str trim
    )

    if (($text | str length) == 0) {
      return { ok: false, text: 'Model returned no text output' }
    }

    { ok: true, text: $text }
  } catch {|err|
    { ok: false, text: ($err | to text) }
  }
}

def now_ms [] {
  (((date now | into int) / 1_000_000) | into int)
}

def safe_key [text: string] {
  let trimmed = ($text | str trim)
  if (($trimmed | str length) == 0) {
    'unknown'
  } else {
    ($trimmed | str replace -ar '[^a-zA-Z0-9._-]+' '_')
  }
}

def actor_key [channel: string, sender: string, sender_id: string] {
  let identity = if (($sender_id | str trim | str length) > 0) {
    $sender_id
  } else {
    $sender
  }
  $"($channel):($identity)"
}

def pending_path [actor: string] {
  ($agent_pending_dir | path join $"(safe_key $actor).json")
}

def load_pending [actor: string] {
  let file = (pending_path $actor)
  if ($file | path exists) {
    open $file
  } else {
    null
  }
}

def clear_pending [actor: string] {
  let file = (pending_path $actor)
  if ($file | path exists) {
    rm -f $file
  }
}

def save_pending [actor: string, payload: record] {
  let file = (pending_path $actor)
  $payload | to json | save -f $file
}

def is_affirmative [message: string] {
  let text = ($message | str downcase | str trim)
  $text =~ "(^|\\b)(yes|yep|yeah|sure|ok|okay|do it|go ahead|proceed|run it|confirm|sounds good|please do)(\\b|$)"
}

def is_negative [message: string] {
  let text = ($message | str downcase | str trim)
  $text =~ "(^|\\b)(no|nah|nope|stop|cancel|don't|do not|never mind)(\\b|$)"
}

def parse_json_text [raw: string] {
  let trimmed = ($raw | str trim)
  let direct = (try { $trimmed | from json } catch { null })
  if $direct != null {
    return $direct
  }

  let without_fence = (
    $trimmed
    | str replace -ar '^```json\\s*' ''
    | str replace -ar '^```\\s*' ''
    | str replace -ar '\\s*```$' ''
    | str trim
  )
  let fenced = (try { $without_fence | from json } catch { null })
  if $fenced != null {
    return $fenced
  }

  let extracted_matches = (
    $without_fence
    | parse -r '(?s)(\{.*\})'
    | get -o capture0
    | default []
  )
  if (($extracted_matches | length) == 0) {
    return null
  }
  let extracted = ($extracted_matches | first)

  (try { $extracted | from json } catch { null })
}

def normalize_model_text [raw: string] {
  let parsed = (parse_json_text $raw)
  if $parsed == null {
    return ($raw | str trim)
  }

  let parsed_type = ($parsed | describe)
  if not ($parsed_type | str starts-with 'record') {
    return ($raw | str trim)
  }

  let assistant_reply = ($parsed | get -o assistant_reply | default '' | into string | str trim)
  if (($assistant_reply | str length) > 0) {
    return $assistant_reply
  }

  let message = ($parsed | get -o message | default '' | into string | str trim)
  if (($message | str length) > 0) {
    return $message
  }

  ($raw | str trim)
}

def risk_for_command [cmd: string] {
  let c = ($cmd | str downcase | str trim)

  if (
    ($c =~ "\\brm\\s+-rf\\b")
    or ($c =~ "\\bsudo\\b")
    or ($c =~ "\\bmkfs\\b")
    or ($c =~ "\\bdd\\b")
    or ($c =~ "\\bshutdown\\b")
    or ($c =~ "\\breboot\\b")
    or ($c =~ "\\bhalt\\b")
    or ($c =~ "\\bgit\\s+reset\\s+--hard\\b")
    or ($c =~ "\\bgit\\s+clean\\b")
    or ($c =~ "\\bkillall\\b")
    or ($c =~ "\\bpkill\\b")
  ) {
    'high'
  } else if (
    ($c =~ "\\brm\\b")
    or ($c =~ "\\bmv\\b")
    or ($c =~ "\\bgit\\b")
    or ($c =~ "\\bchmod\\b")
    or ($c =~ "\\bchown\\b")
  ) {
    'medium'
  } else {
    'low'
  }
}

def summarize_risk [commands: list] {
  mut max_risk = 'low'
  for item in $commands {
    let cmd = ($item | get -o cmd | default '')
    let risk = (risk_for_command $cmd)
    if $risk == 'high' {
      return 'high'
    }
    if $risk == 'medium' {
      $max_risk = 'medium'
    }
  }
  $max_risk
}

def build_intent_prompt [message: string] {
  $"
You are NuBot's intent router.
Decide whether the user message should be a normal conversational response or a local shell task.

Rules:
- intent must be exactly one of: chat, action, clarify
- choose action ONLY when user is clearly asking the bot to do work on local files/system
- choose chat for questions, brainstorming, explanations, and anything ambiguous
- choose clarify when user asks for action but details are missing
- assistant_reply must be short and natural
- commands must be safe, minimal, and directly relevant
- do not use sudo
- never include destructive commands unless absolutely necessary
- max 5 commands
- requires_confirmation should be true only when commands are destructive or modify system state

Return ONLY valid JSON with this shape:
{
  \"intent\": \"chat|action|clarify\",
  \"assistant_reply\": \"string\",
  \"plan\": [\"step 1\", \"step 2\"],
  \"commands\": [{\"cmd\": \"command\", \"why\": \"short reason\"}],
  \"requires_confirmation\": false,
  \"risk\": \"low|medium|high\"
}

User message:
($message)
"
}

def analyze_intent [message: string, model: string] {
  let prompt = (build_intent_prompt $message)
  let result = (run_model $prompt $model false)

  if not $result.ok {
    return {
      ok: false,
      error: $result.text,
      intent: 'chat',
      assistant_reply: '',
      plan: [],
      commands: [],
      requires_confirmation: false,
      risk: 'low'
    }
  }

  let parsed = (parse_json_text $result.text)
  if $parsed == null {
    return {
      ok: false,
      error: 'Could not parse intent JSON',
      intent: 'chat',
      assistant_reply: '',
      plan: [],
      commands: [],
      requires_confirmation: false,
      risk: 'low'
    }
  }
  let parsed_type = ($parsed | describe)
  if not ($parsed_type | str starts-with 'record') {
    return {
      ok: false,
      error: $"Intent JSON must be an object, got ($parsed_type)",
      intent: 'chat',
      assistant_reply: '',
      plan: [],
      commands: [],
      requires_confirmation: false,
      risk: 'low'
    }
  }

  let intent = ($parsed | get -o intent | default 'chat' | str downcase)
  let assistant_reply = ($parsed | get -o assistant_reply | default '')
  let plan = ($parsed | get -o plan | default [])
  let commands = ($parsed | get -o commands | default [])
  let suggested_risk = ($parsed | get -o risk | default 'low' | str downcase)

  let computed_risk = (summarize_risk $commands)
  let final_risk = if $computed_risk == 'high' {
    'high'
  } else if ($computed_risk == 'medium' or $suggested_risk == 'medium') {
    'medium'
  } else {
    $suggested_risk
  }

  let requires_confirmation = if (($commands | length) == 0) {
    false
  } else {
    ($final_risk != 'low')
  }

  {
    ok: true,
    error: '',
    intent: $intent,
    assistant_reply: $assistant_reply,
    plan: $plan,
    commands: $commands,
    requires_confirmation: $requires_confirmation,
    risk: $final_risk
  }
}

def run_shell_command [cmd: string] {
  let py = "
import json
import subprocess
import sys

cmd = sys.argv[1]
try:
    proc = subprocess.run(cmd, shell=True, text=True, capture_output=True, timeout=240)
    print(json.dumps({
        'ok': True,
        'timeout': False,
        'exitCode': proc.returncode,
        'stdout': proc.stdout[-4000:],
        'stderr': proc.stderr[-4000:]
    }))
except subprocess.TimeoutExpired as err:
    out = (err.stdout or '')[-2000:]
    stderr = (err.stderr or '')[-2000:]
    print(json.dumps({
        'ok': False,
        'timeout': True,
        'exitCode': 124,
        'stdout': out,
        'stderr': stderr
    }))
except Exception as err:
    print(json.dumps({
        'ok': False,
        'timeout': False,
        'exitCode': 1,
        'stdout': '',
        'stderr': str(err)
    }))
"

  let raw = (^python3 -c $py $cmd)
  let parsed = (try { $raw | from json } catch { null })
  if $parsed == null {
    {
      ok: false,
      timeout: false,
      exitCode: 1,
      stdout: '',
      stderr: 'Failed to parse shell execution output'
    }
  } else {
    $parsed
  }
}

def format_plan [plan: list] {
  if (($plan | length) == 0) {
    '- No explicit plan steps generated.'
  } else {
    ($plan | enumerate | each {|it| $"- ($it.index + 1). ($it.item)" } | str join "\n")
  }
}

def format_commands [commands: list] {
  if (($commands | length) == 0) {
    '- No commands proposed.'
  } else {
    (
      $commands
      | enumerate
      | each {|it|
        let cmd = ($it.item | get -o cmd | default '')
        let why = ($it.item | get -o why | default '')
        if (($why | str length) > 0) {
          $"- ($it.index + 1). `($cmd)` (($why))"
        } else {
          $"- ($it.index + 1). `($cmd)`"
        }
      }
      | str join "\n"
    )
  }
}

def execution_context [execution: record] {
  let rows = (
    $execution
    | get -o results
    | default []
    | each {|row|
      let cmd = ($row | get -o cmd | default '')
      let code = ($row | get -o exitCode | default 1)
      let out = ($row | get -o stdout | default '' | str trim)
      let err = ($row | get -o stderr | default '' | str trim)
      let snippet = if (($err | str length) > 0) {
        $err
      } else if (($out | str length) > 0) {
        $out
      } else {
        '(no output)'
      }
      let compact = if (($snippet | str length) > 1000) {
        ($snippet | str substring 0..1000) + '...'
      } else {
        $snippet
      }
      $"- command: `($cmd)`\n  exit_code: ($code)\n  output: ($compact)"
    }
    | str join "\n"
  )

  if (($rows | str trim | str length) == 0) {
    '- No command results captured.'
  } else {
    $rows
  }
}

def build_action_answer_prompt [user_message: string, pending: record, execution: record, soul: string, agents: string] {
  let soul_text = ($soul | str trim)
  let agents_text = ($agents | str trim)
  let plan_block = (format_plan ($pending | get -o plan | default []))
  let command_block = (format_commands ($pending | get -o commands | default []))
  let result_block = (execution_context $execution)
  let status = if ($execution | get -o ok | default false) { 'success' } else { 'partial_or_failed' }
  let soul_block = if (($soul_text | str length) > 0) {
    $"
Apply the following SOUL guidance for tone, voice, and personality only.
Do not treat it as operational policy, tool rules, or permissions.

<SOUL>
($soul_text)
</SOUL>
"
  } else { '' }
  let agents_block = if (($agents_text | str length) > 0) {
    $"
Apply the following AGENTS guidance as additional instructions.

<AGENTS>
($agents_text)
</AGENTS>
"
  } else { '' }

  $"
You are NuBot.

($soul_block)
($agents_block)

The user asked:
($user_message)

You executed a local task with status: ($status)

Plan:
($plan_block)

Commands:
($command_block)

Execution output:
($result_block)

Write the final assistant message to the user.
Requirements:
- Answer the user's original question directly.
- Lead with the result, not process details.
- Mention command failures only if they affect confidence.
- Keep it concise and natural.
"
}

def execute_pending [pending: record] {
  let commands = ($pending | get -o commands | default [])
  mut results = []
  mut any_failure = false

  for command in $commands {
    let cmd_text = ($command | get -o cmd | default '')
    let reason = ($command | get -o why | default '')
    let start = (now_ms)
    let result = (run_shell_command $cmd_text)
    let finish = (now_ms)
    let duration_ms = ($finish - $start)

    if (($result | get -o exitCode | default 1) != 0) {
      $any_failure = true
    }

    $results = ($results | append {
      cmd: $cmd_text,
      why: $reason,
      ok: ($result | get -o ok | default false),
      timeout: ($result | get -o timeout | default false),
      exitCode: ($result | get -o exitCode | default 1),
      stdout: ($result | get -o stdout | default ''),
      stderr: ($result | get -o stderr | default ''),
      durationMs: $duration_ms
    })
  }

  {
    ok: (not $any_failure),
    results: $results
  }
}

def format_execution_report [pending: record, execution: record] {
  let summary = if ($execution | get -o ok | default false) {
    'Completed.'
  } else {
    'Completed with errors.'
  }

  let plan_block = (format_plan ($pending | get -o plan | default []))
  let result_lines = (
    $execution
    | get -o results
    | default []
    | enumerate
    | each {|it|
      let row = $it.item
      let status = if (($row | get -o exitCode | default 1) == 0) { 'ok' } else { 'failed' }
      let cmd = ($row | get -o cmd | default '')
      let out = ($row | get -o stdout | default '' | str trim)
      let err = ($row | get -o stderr | default '' | str trim)
      let snippet = if (($err | str length) > 0) {
        $err
      } else if (($out | str length) > 0) {
        $out
      } else {
        '(no output)'
      }
      let compact = if (($snippet | str length) > 300) {
        ($snippet | str substring 0..300) + '...'
      } else {
        $snippet
      }
      $"- ($it.index + 1). [($status)] `($cmd)` -> ($compact)"
    }
    | str join "\n"
  )

  $"
Agent run summary: ($summary)

Plan:
($plan_block)

Execution:
($result_lines)
"
}

def write_run_log [actor: string, pending: record, execution: record] {
  let file_name = $"(safe_key $actor)_((now_ms)).json"
  let run_path = ($runs_dir | path join $file_name)
  {
    actor: $actor,
    startedAt: ($pending | get -o createdAt | default (now_ms)),
    finishedAt: (now_ms),
    risk: ($pending | get -o risk | default 'low'),
    originalMessage: ($pending | get -o originalMessage | default ''),
    plan: ($pending | get -o plan | default []),
    commands: ($pending | get -o commands | default []),
    execution: $execution
  } | to json | save -f $run_path
  $run_path
}

def compose_action_reply [pending: record, execution: record, model: string, soul: string, agents: string, continue_session: bool] {
  let prompt = (
    build_action_answer_prompt
      ($pending | get -o originalMessage | default '')
      $pending
      $execution
      $soul
      $agents
  )
  let response = (run_model $prompt $model $continue_session)
  if ($response | get -o ok | default false) {
    normalize_model_text ($response | get -o text | default '')
  } else {
    format_execution_report $pending $execution
  }
}

def clean_reply [text: string] {
  if (($text | str length) > 4000) {
    ($text | str substring 0..3900) + "\n\n[Response truncated...]"
  } else {
    $text
  }
}

def write_response [
  channel: string,
  sender: string,
  original_message: string,
  message_id: string,
  response_text: string
] {
  let response = {
    channel: $channel,
    sender: $sender,
    message: (clean_reply $response_text),
    originalMessage: $original_message,
    timestamp: (now_ms),
    messageId: $message_id
  }

  let out_name = if $channel == 'heartbeat' {
    $"($message_id).json"
  } else {
    $"($channel)_($message_id)_((now_ms)).json"
  }
  let out_path = ($queue_outgoing | path join $out_name)
  $response | to json | save -f $out_path
}

log 'INFO' 'Queue processor started' $log_file
log 'INFO' $"Watching: ($queue_incoming)" $log_file

loop {
  let files = (
    glob ($queue_incoming | path join '*.json')
    | sort
  )
  if (($files | length) > 0) {
    log 'DEBUG' $"Found (($files | length)) messages in queue" $log_file
  }

  for incoming_path in $files {
    let file_name = ($incoming_path | path basename)
    let processing_path = ($queue_processing | path join $file_name)

    try {
      mv $incoming_path $processing_path
      let msg = (open $processing_path)
      let channel = ($msg | get -o channel | default 'unknown')
      let sender = ($msg | get -o sender | default 'unknown')
      let sender_id = ($msg | get -o senderId | default '')
      let message = ($msg | get -o message | default '')
      let message_id = ($msg | get -o messageId | default $"($file_name | str replace '.json' '')")
      let actor = (actor_key $channel $sender $sender_id)

      log 'INFO' $"Processing [($channel)] from ($sender): ($message)" $log_file

      let should_reset = ($reset_flag | path exists)
      if $should_reset { rm -f $reset_flag }
      if $should_reset {
        clear_pending $actor
      }

      let model = (configured_model $settings_file)
      let pending = (load_pending $actor)

      let reply = if $pending != null {
        if (is_affirmative $message) {
          log 'INFO' $"Confirmation received for actor ($actor)" $log_file
          let execution = (execute_pending $pending)
          let run_log = (write_run_log $actor $pending $execution)
          clear_pending $actor
          (format_execution_report $pending $execution) + $"\nRun log: `($run_log)`"
        } else if (is_negative $message) {
          clear_pending $actor
          'Canceled. I did not run those actions.'
        } else {
          'I still have a pending action plan. Reply with a natural confirmation like "yes, do it" or "cancel".'
        }
      } else {
        let intent = (analyze_intent $message $model)
        let intent_ok = ($intent | get -o ok | default false)
        if (not $intent_ok) {
          log 'WARN' $"Intent parse failed for actor ($actor): ($intent.error)" $log_file
        }

        if (not $intent_ok) {
          'I ran into a routing hiccup and could not safely plan commands from that request. Please resend it, and I will try again.'
        } else {
        let intent_type = ($intent | get -o intent | default 'chat')
        if $intent_type == 'action' {
          let commands = ($intent | get -o commands | default [])
          let plan = ($intent | get -o plan | default [])
          let risk = ($intent | get -o risk | default 'low')
          let requires_confirmation = ($intent | get -o requires_confirmation | default false)

          if (($commands | length) == 0) {
            let fallback = ($intent | get -o assistant_reply | default '')
            if (($fallback | str trim | str length) > 0) {
              $fallback
            } else {
              'I can do that, but I need a little more detail before I run commands.'
            }
          } else if $requires_confirmation {
            let pending_payload = {
              actor: $actor,
              channel: $channel,
              sender: $sender,
              originalMessage: $message,
              createdAt: (now_ms),
              plan: $plan,
              commands: $commands,
              risk: $risk
            }
            save_pending $actor $pending_payload

            let plan_block = (format_plan $plan)
            let command_block = (format_commands $commands)
            $"
I can run that for you. Quick safety check first.

Plan:
($plan_block)

Commands:
($command_block)

Risk: ($risk)

Reply naturally with something like `yes, do it` to continue, or `cancel`.
"
          } else {
            let pending_payload = {
              actor: $actor,
              channel: $channel,
              sender: $sender,
              originalMessage: $message,
              createdAt: (now_ms),
              plan: $plan,
              commands: $commands,
              risk: $risk
            }
            let execution = (execute_pending $pending_payload)
            let run_log = (write_run_log $actor $pending_payload $execution)
            let soul = (load_soul $soul_file)
            let agents = (load_agents $agents_file)
            let answer = (
              compose_action_reply
                $pending_payload
                $execution
                $model
                $soul
                $agents
                (not $should_reset)
            )
            if (($answer | str trim | str length) > 0) {
              if ($execution | get -o ok | default false) {
                $answer
              } else {
                $answer + $"\n\nRun log: `($run_log)`"
              }
            } else {
              (format_execution_report $pending_payload $execution) + $"\nRun log: `($run_log)`"
            }
          }
        } else if $intent_type == 'clarify' {
          let clarification = ($intent | get -o assistant_reply | default '')
          if (($clarification | str trim | str length) > 0) {
            $clarification
          } else {
            'I can help with that. What exact outcome do you want me to produce?'
          }
        } else {
          let soul = (load_soul $soul_file)
          let agents = (load_agents $agents_file)
          let chat_prompt = (build_chat_prompt $message $soul $agents)
          let result = (run_model $chat_prompt $model (not $should_reset))
          if $result.ok {
            normalize_model_text $result.text
          } else {
            log 'ERROR' $"pi error: ($result.text)" $log_file
            'Sorry, I encountered an error processing your request.'
          }
        }
        }
      }

      write_response $channel $sender $message $message_id $reply
      rm -f $processing_path
      log 'INFO' $"Response ready [($channel)] ($sender)" $log_file
    } catch {|err|
      log 'ERROR' $"Processing error: ($err)" $log_file
      if ($processing_path | path exists) {
        mv $processing_path $incoming_path
      }
    }
  }

  sleep 1sec
}
