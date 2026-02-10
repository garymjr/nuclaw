#!/usr/bin/env nu

const script_dir = (path self | path dirname | path dirname)
const state_dir = ($script_dir | path join '.nuclaw')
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

print ''
print 'Model for queue processing'
print 'Default for testing is opencode/big-pickle'
let model_in = (input 'Model [default: opencode/big-pickle]: ')
let opencode_model = if (($model_in | str trim | str length) == 0) { 'opencode/big-pickle' } else { $model_in }

let hb_in = (input 'Heartbeat interval seconds [default: 500]: ')
let heartbeat_interval = try {
  if (($hb_in | str trim | str length) == 0) { 500 } else { $hb_in | into int }
} catch { 500 }

{
  channel: $channel,
  discord_bot_token: $discord_token,
  heartbeat_interval: $heartbeat_interval,
  opencode_model: $opencode_model
} | to json | save -f $settings_file

if not ($heartbeat_file | path exists) {
  'Quick status check: Any pending tasks or issues? Keep response to 1-2 sentences.' | save -f $heartbeat_file
}

print ''
print $"Saved config: ($settings_file)"
print 'Run: ./nuclaw.nu start'
