#!/usr/bin/env node
/**
 * Discord Client for NuClaw
 * Writes DM messages to queue and reads responses
 * Does NOT call the LLM directly - that's handled by the Nu queue processor
 */

import { Client, Events, GatewayIntentBits, Partials, Message, TextBasedChannel } from 'discord.js';
import 'dotenv/config';
import fs from 'fs';
import path from 'path';

const SCRIPT_DIR = path.resolve(__dirname, '..');
const QUEUE_INCOMING = path.join(SCRIPT_DIR, '.nuclaw/queue/incoming');
const QUEUE_OUTGOING = path.join(SCRIPT_DIR, '.nuclaw/queue/outgoing');
const LOG_FILE = path.join(SCRIPT_DIR, '.nuclaw/logs/discord.log');
const SETTINGS_FILE = path.join(SCRIPT_DIR, '.nuclaw/settings.json');

// Ensure directories exist
[QUEUE_INCOMING, QUEUE_OUTGOING, path.dirname(LOG_FILE)].forEach(dir => {
    if (!fs.existsSync(dir)) {
        fs.mkdirSync(dir, { recursive: true });
    }
});

// Validate bot token
const DISCORD_BOT_TOKEN = process.env.DISCORD_BOT_TOKEN;
if (!DISCORD_BOT_TOKEN || DISCORD_BOT_TOKEN === 'your_token_here') {
    console.error('ERROR: DISCORD_BOT_TOKEN is not set in .env file');
    process.exit(1);
}

interface PendingMessage {
    message: Message;
    timestamp: number;
}

interface QueueData {
    channel: string;
    sender: string;
    senderId: string;
    message: string;
    timestamp: number;
    messageId: string;
}

interface ResponseData {
    channel: string;
    sender: string;
    message: string;
    originalMessage: string;
    timestamp: number;
    messageId: string;
}

interface AccessConfig {
    owner: string;
    trustedUsers: string[];
}

// Track pending messages (waiting for response)
const pendingMessages = new Map<string, PendingMessage>();

// Logger
function log(level: string, message: string): void {
    const timestamp = new Date().toISOString();
    const logMessage = `[${timestamp}] [${level}] ${message}\n`;
    console.log(logMessage.trim());
    fs.appendFileSync(LOG_FILE, logMessage);
}

// Split long messages for Discord's 2000 char limit
function splitMessage(text: string, maxLength = 2000): string[] {
    if (!text || text.trim().length === 0) {
        return [];
    }

    if (text.length <= maxLength) {
        return [text];
    }

    const chunks: string[] = [];
    let remaining = text;

    while (remaining.length > 0) {
        if (remaining.length <= maxLength) {
            chunks.push(remaining);
            break;
        }

        // Try to split at a newline boundary
        let splitIndex = remaining.lastIndexOf('\n', maxLength);

        // Fall back to space boundary
        if (splitIndex <= 0) {
            splitIndex = remaining.lastIndexOf(' ', maxLength);
        }

        // Hard-cut if no good boundary found
        if (splitIndex <= 0) {
            splitIndex = maxLength;
        }

        const chunk = remaining.substring(0, splitIndex);
        if (chunk.trim().length > 0) {
            chunks.push(chunk);
        }
        remaining = remaining.substring(splitIndex).replace(/^\n/, '');
    }

    return chunks.filter(chunk => chunk.trim().length > 0);
}

function channelCanSendTyping(channel: unknown): channel is { sendTyping: () => Promise<unknown> } {
    return !!channel && typeof (channel as { sendTyping?: unknown }).sendTyping === 'function';
}

function channelCanSend(channel: unknown): channel is { send: (content: string) => Promise<unknown> } {
    return !!channel && typeof (channel as { send?: unknown }).send === 'function';
}

function parseString(value: unknown): string {
    return typeof value === 'string' ? value.trim() : '';
}

function parseStringArray(value: unknown): string[] {
    if (!Array.isArray(value)) {
        return [];
    }
    return value
        .map(item => (typeof item === 'string' ? item.trim() : ''))
        .filter(item => item.length > 0);
}

function loadDiscordAccessConfig(): AccessConfig {
    if (!fs.existsSync(SETTINGS_FILE)) {
        return { owner: '', trustedUsers: [] };
    }

    try {
        const raw = JSON.parse(fs.readFileSync(SETTINGS_FILE, 'utf8')) as Record<string, unknown>;
        const ownerRecord = (raw.owner ?? {}) as Record<string, unknown>;
        const trustedRecord = (raw.trusted_users ?? {}) as Record<string, unknown>;

        const owner = parseString(ownerRecord.discord ?? raw.discord_owner);
        const trustedUsers = parseStringArray(trustedRecord.discord ?? raw.discord_trusted_users);
        return { owner, trustedUsers };
    } catch (error) {
        log('WARN', `Failed to parse settings.json for access control: ${(error as Error).message}`);
        return { owner: '', trustedUsers: [] };
    }
}

function buildAllowedUserIds(config: AccessConfig): Set<string> {
    const allowed = new Set<string>();
    if (config.owner.length > 0) {
        allowed.add(config.owner);
    }
    for (const trusted of config.trustedUsers) {
        if (trusted.length > 0) {
            allowed.add(trusted);
        }
    }
    return allowed;
}

const discordAccessConfig = loadDiscordAccessConfig();
const allowedDiscordUserIds = buildAllowedUserIds(discordAccessConfig);
if (allowedDiscordUserIds.size === 0) {
    log('WARN', 'No Discord owner/trusted users configured. Bot will ignore all incoming Discord messages.');
} else {
    log('INFO', `Discord access control enabled for ${allowedDiscordUserIds.size} user(s).`);
}

// Initialize Discord client
const client = new Client({
    intents: [
        GatewayIntentBits.Guilds,
        GatewayIntentBits.GuildMessages,
        GatewayIntentBits.DirectMessages,
        GatewayIntentBits.MessageContent,
    ],
    partials: [
        Partials.Channel,
        Partials.Message,
    ],
});

// Client ready
client.on(Events.ClientReady, (readyClient) => {
    log('INFO', `Discord bot connected as ${readyClient.user.tag}`);
    log('INFO', 'Listening for DMs and @mentions...');
});

// Message received - Write to queue
client.on(Events.MessageCreate, async (message: Message) => {
    try {
        // Skip bot messages
        if (message.author.bot) {
            return;
        }

        if (!allowedDiscordUserIds.has(message.author.id)) {
            log('INFO', `Ignoring unauthorized Discord user ${message.author.id}`);
            return;
        }

        // Skip empty messages
        if (!message.content || message.content.trim().length === 0) {
            return;
        }

        const isGuildMessage = !!message.guild;
        const botUser = client.user;
        const isMentioned = botUser ? message.mentions.has(botUser.id) : false;

        // In guild channels, only respond when explicitly mentioned
        if (isGuildMessage && !isMentioned) {
            return;
        }

        // Strip bot mention from guild messages so the model gets just the prompt text
        let promptText = message.content;
        if (isGuildMessage && botUser) {
            const mentionPattern = new RegExp(`<@!?${botUser.id}>`, 'g');
            promptText = promptText.replace(mentionPattern, '').trim();
        }

        // Skip if the message only contained a mention and no prompt
        if (promptText.length === 0) {
            return;
        }

        const sender = message.author.displayName || message.author.username;

        log('INFO', `Message from ${sender}: ${promptText.substring(0, 50)}...`);

        // Check for reset command
        if (promptText.trim().match(/^[!/]reset$/i)) {
            log('INFO', 'Reset command received');

            // Create reset flag
            const resetFlagPath = path.join(SCRIPT_DIR, '.nuclaw/reset_flag');
            fs.writeFileSync(resetFlagPath, 'reset');

            // Reply immediately
            await message.reply('Conversation reset! Next message will start a fresh conversation.');
            return;
        }

        // Show typing indicator
        if (channelCanSendTyping(message.channel)) {
            await message.channel.sendTyping();
        }

        // Generate unique message ID
        const messageId = `${Date.now()}_${Math.random().toString(36).substring(7)}`;

        // Write to incoming queue
        const queueData: QueueData = {
            channel: 'discord',
            sender: sender,
            senderId: message.author.id,
            message: promptText,
            timestamp: Date.now(),
            messageId: messageId,
        };

        const queueFile = path.join(QUEUE_INCOMING, `discord_${messageId}.json`);
        fs.writeFileSync(queueFile, JSON.stringify(queueData, null, 2));

        log('INFO', `Queued message ${messageId}`);

        // Store pending message for response
        pendingMessages.set(messageId, {
            message: message,
            timestamp: Date.now(),
        });

        // Clean up old pending messages (older than 5 minutes)
        const fiveMinutesAgo = Date.now() - (5 * 60 * 1000);
        for (const [id, data] of pendingMessages.entries()) {
            if (data.timestamp < fiveMinutesAgo) {
                pendingMessages.delete(id);
            }
        }

    } catch (error) {
        log('ERROR', `Message handling error: ${(error as Error).message}`);
    }
});

// Watch for responses in outgoing queue
async function checkOutgoingQueue(): Promise<void> {
    try {
        const files = fs.readdirSync(QUEUE_OUTGOING)
            .filter(f => f.startsWith('discord_') && f.endsWith('.json'));

        for (const file of files) {
            const filePath = path.join(QUEUE_OUTGOING, file);

            try {
                const responseData: ResponseData = JSON.parse(fs.readFileSync(filePath, 'utf8'));
                const { messageId, message: responseText, sender } = responseData;

                // Find pending message
                const pending = pendingMessages.get(messageId);
                if (pending) {
                    // Split message if needed (Discord 2000 char limit)
                    const chunks = splitMessage(responseText);
                    const safeChunks = chunks.length > 0
                        ? chunks
                        : ['I completed the task, but the response was empty. Ask me to retry.'];

                    // First chunk as reply, rest as follow-up messages
                    await pending.message.reply(safeChunks[0]);
                    for (let i = 1; i < safeChunks.length; i++) {
                        if (channelCanSend(pending.message.channel)) {
                            await pending.message.channel.send(safeChunks[i]);
                        }
                    }

                    log('INFO', `Sent response to ${sender} (${responseText.length} chars, ${safeChunks.length} message(s))`);

                    // Clean up
                    pendingMessages.delete(messageId);
                    fs.unlinkSync(filePath);
                } else {
                    // Message too old or already processed
                    log('WARN', `No pending message for ${messageId}, cleaning up`);
                    fs.unlinkSync(filePath);
                }
            } catch (error) {
                log('ERROR', `Error processing response file ${file}: ${(error as Error).message}`);
                // Don't delete file on error, might retry
            }
        }
    } catch (error) {
        log('ERROR', `Outgoing queue error: ${(error as Error).message}`);
    }
}

// Check outgoing queue every second
setInterval(() => {
    void checkOutgoingQueue();
}, 1000);

// Refresh typing indicator every 8 seconds (Discord typing expires after ~10s)
setInterval(() => {
    for (const [, data] of pendingMessages.entries()) {
        if (channelCanSendTyping(data.message.channel)) {
            data.message.channel.sendTyping().catch(() => {
                // Ignore typing errors silently
            });
        }
    }
}, 8000);

// Graceful shutdown
process.on('SIGINT', () => {
    log('INFO', 'Shutting down Discord client...');
    client.destroy();
    process.exit(0);
});

process.on('SIGTERM', () => {
    log('INFO', 'Shutting down Discord client...');
    client.destroy();
    process.exit(0);
});

process.on('unhandledRejection', (reason) => {
    const message = reason instanceof Error ? reason.message : String(reason);
    log('ERROR', `Unhandled rejection: ${message}`);
});

// Start client
log('INFO', 'Starting Discord client...');
client.login(DISCORD_BOT_TOKEN);
