#!/usr/bin/env nu

const script_dir = (path self | path dirname | path dirname)
const state_dir = ($nu.home-path | path join '.nuclaw')
const settings_file = ($state_dir | path join 'settings.json')
const heartbeat_file = ($state_dir | path join 'heartbeat.md')

mkdir $state_dir

print ''
print 'TinyClaw -> NuClaw Setup'
print '========================='
print ''
print 'Which messaging channel do you want to use?'
print '1) Discord'
print '2) WhatsApp'
print '3) Both'
let channel_choice = (input 'Choose [1-3]: ')
let channel = match $channel_choice {
  '1' => 'discord'
  '2' => 'whatsapp'
  '3' => 'both'
  _ => {
    print 'Invalid choice, defaulting to both'
    'both'
  }
}

let discord_token = if ($channel == 'discord' or $channel == 'both') {
  input 'Discord bot token: '
} else {
  ''
}

let discord_owner = if ($channel == 'discord' or $channel == 'both') {
  input 'Discord owner user ID: '
} else {
  ''
}

let discord_trusted_raw = if ($channel == 'discord' or $channel == 'both') {
  input 'Discord trusted user IDs (comma-separated, optional): '
} else {
  ''
}
let discord_trusted = (
  $discord_trusted_raw
  | split row ','
  | each {|it| $it | str trim }
  | where {|it| ($it | str length) > 0 }
)

let whatsapp_owner = if ($channel == 'whatsapp' or $channel == 'both') {
  input 'WhatsApp owner ID (example: 15551234567@c.us): '
} else {
  ''
}

let whatsapp_trusted_raw = if ($channel == 'whatsapp' or $channel == 'both') {
  input 'WhatsApp trusted IDs (comma-separated, optional): '
} else {
  ''
}
let whatsapp_trusted = (
  $whatsapp_trusted_raw
  | split row ','
  | each {|it| $it | str trim }
  | where {|it| ($it | str length) > 0 }
)

print ''
print 'Model for queue processing'
print 'Leave blank to use pi default model.'
print 'Tip: for explicit provider, use provider/model (example: opencode/minimax-m2.1-free).'
let model_in = (input 'Model [default: pi configured default]: ')
let pi_model = ($model_in | str trim)

let hb_in = (input 'Heartbeat interval seconds [default: 500]: ')
let heartbeat_interval = try {
  if (($hb_in | str trim | str length) == 0) { 500 } else { $hb_in | into int }
} catch { 500 }

{
  channel: $channel,
  discord_bot_token: $discord_token,
  owner: {
    discord: ($discord_owner | str trim),
    whatsapp: ($whatsapp_owner | str trim)
  },
  trusted_users: {
    discord: $discord_trusted,
    whatsapp: $whatsapp_trusted
  },
  heartbeat_interval: $heartbeat_interval,
  pi_model: $pi_model
} | to json | save -f $settings_file

if not ($heartbeat_file | path exists) {
  'Quick status check: Any pending tasks or issues? Keep response to 1-2 sentences.' | save -f $heartbeat_file
}

print ''
print $"Saved config: ($settings_file)"
print 'Run: ./nuclaw.nu start'
