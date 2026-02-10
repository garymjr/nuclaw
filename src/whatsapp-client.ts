#!/usr/bin/env node
/**
 * WhatsApp Client for NuClaw
 * Writes messages to queue and reads responses
 * Does NOT call the LLM directly - that's handled by the Nu queue processor
 */

import { Client, LocalAuth, Message, Chat } from 'whatsapp-web.js';
import qrcode from 'qrcode-terminal';
import fs from 'fs';
import path from 'path';

const SCRIPT_DIR = path.resolve(__dirname, '..');
const QUEUE_INCOMING = path.join(SCRIPT_DIR, '.nuclaw/queue/incoming');
const QUEUE_OUTGOING = path.join(SCRIPT_DIR, '.nuclaw/queue/outgoing');
const LOG_FILE = path.join(SCRIPT_DIR, '.nuclaw/logs/whatsapp.log');
const SESSION_DIR = path.join(SCRIPT_DIR, '.nuclaw/whatsapp-session');
const SETTINGS_FILE = path.join(SCRIPT_DIR, '.nuclaw/settings.json');

// Ensure directories exist
[QUEUE_INCOMING, QUEUE_OUTGOING, path.dirname(LOG_FILE), SESSION_DIR].forEach(dir => {
    if (!fs.existsSync(dir)) {
        fs.mkdirSync(dir, { recursive: true });
    }
});

interface PendingMessage {
    message: Message;
    chat: Chat;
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

function loadWhatsAppAccessConfig(): AccessConfig {
    if (!fs.existsSync(SETTINGS_FILE)) {
        return { owner: '', trustedUsers: [] };
    }

    try {
        const raw = JSON.parse(fs.readFileSync(SETTINGS_FILE, 'utf8')) as Record<string, unknown>;
        const ownerRecord = (raw.owner ?? {}) as Record<string, unknown>;
        const trustedRecord = (raw.trusted_users ?? {}) as Record<string, unknown>;

        const owner = parseString(ownerRecord.whatsapp ?? raw.whatsapp_owner);
        const trustedUsers = parseStringArray(trustedRecord.whatsapp ?? raw.whatsapp_trusted_users);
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

const whatsappAccessConfig = loadWhatsAppAccessConfig();
const allowedWhatsAppUserIds = buildAllowedUserIds(whatsappAccessConfig);
if (allowedWhatsAppUserIds.size === 0) {
    log('WARN', 'No WhatsApp owner/trusted users configured. Bot will ignore all incoming WhatsApp messages.');
} else {
    log('INFO', `WhatsApp access control enabled for ${allowedWhatsAppUserIds.size} user(s).`);
}

// Initialize WhatsApp client
const client = new Client({
    authStrategy: new LocalAuth({
        dataPath: SESSION_DIR
    }),
    puppeteer: {
        headless: true,
        args: [
            '--no-sandbox',
            '--disable-setuid-sandbox',
            '--disable-dev-shm-usage',
            '--disable-accelerated-2d-canvas',
            '--no-first-run',
            '--no-zygote',
            '--disable-gpu'
        ]
    }
});

// QR Code for authentication
client.on('qr', (qr: string) => {
    log('INFO', 'Scan this QR code with WhatsApp:');
    console.log('\n');

    // Display in tmux pane
    qrcode.generate(qr, { small: true });

    // Save to file for nuclaw.nu to display (avoids tmux capture distortion)
    const channelsDir = path.join(SCRIPT_DIR, '.nuclaw/channels');
    if (!fs.existsSync(channelsDir)) {
        fs.mkdirSync(channelsDir, { recursive: true });
    }
    const qrFile = path.join(channelsDir, 'whatsapp_qr.txt');
    qrcode.generate(qr, { small: true }, (code) => {
        fs.writeFileSync(qrFile, code);
        log('INFO', 'QR code saved to .nuclaw/channels/whatsapp_qr.txt');
    });

    console.log('\n');
    log('INFO', 'Open WhatsApp → Settings → Linked Devices → Link a Device');
});

// Authentication success
client.on('authenticated', () => {
    log('INFO', 'WhatsApp authenticated successfully!');
});

// Client ready
client.on('ready', () => {
    log('INFO', '✓ WhatsApp client connected and ready!');
    log('INFO', 'Listening for messages...');

    // Create ready flag for nuclaw.nu
    const readyFile = path.join(SCRIPT_DIR, '.nuclaw/channels/whatsapp_ready');
    fs.writeFileSync(readyFile, Date.now().toString());
});

// Message received - Write to queue
client.on('message_create', async (message: Message) => {
    try {
        // Skip outgoing messages
        if (message.fromMe) {
            return;
        }

        if (!allowedWhatsAppUserIds.has(message.from)) {
            log('INFO', `Ignoring unauthorized WhatsApp user ${message.from}`);
            return;
        }

        // Skip non-chat messages
        if (message.type !== 'chat') {
            return;
        }

        // Skip empty messages
        if (!message.body || message.body.trim().length === 0) {
            return;
        }

        const chat = await message.getChat();
        const contact = await message.getContact();
        const sender = contact.pushname || contact.name || message.from;

        // Skip group messages
        if (chat.isGroup) {
            return;
        }

        log('INFO', `📱 Message from ${sender}: ${message.body.substring(0, 50)}...`);

        // Check for reset command
        if (message.body.trim().match(/^[!/]reset$/i)) {
            log('INFO', '🔄 Reset command received');

            // Create reset flag
            const resetFlagPath = path.join(SCRIPT_DIR, '.nuclaw/reset_flag');
            fs.writeFileSync(resetFlagPath, 'reset');

            // Reply immediately
            await message.reply('✅ Conversation reset! Next message will start a fresh conversation.');
            return;
        }

        // Show typing indicator
        await chat.sendStateTyping();

        // Generate unique message ID
        const messageId = `${Date.now()}_${Math.random().toString(36).substring(7)}`;

        // Write to incoming queue
        const queueData: QueueData = {
            channel: 'whatsapp',
            sender: sender,
            senderId: message.from,
            message: message.body,
            timestamp: Date.now(),
            messageId: messageId
        };

        const queueFile = path.join(QUEUE_INCOMING, `whatsapp_${messageId}.json`);
        fs.writeFileSync(queueFile, JSON.stringify(queueData, null, 2));

        log('INFO', `✓ Queued message ${messageId}`);

        // Store pending message for response
        pendingMessages.set(messageId, {
            message: message,
            chat: chat,
            timestamp: Date.now()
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
function checkOutgoingQueue(): void {
    try {
        const files = fs.readdirSync(QUEUE_OUTGOING)
            .filter(f => f.startsWith('whatsapp_') && f.endsWith('.json'));

        for (const file of files) {
            const filePath = path.join(QUEUE_OUTGOING, file);

            try {
                const responseData: ResponseData = JSON.parse(fs.readFileSync(filePath, 'utf8'));
                const { messageId, message: responseText, sender } = responseData;

                // Find pending message
                const pending = pendingMessages.get(messageId);
                if (pending) {
                    // Send response
                    pending.message.reply(responseText);
                    log('INFO', `✓ Sent response to ${sender} (${responseText.length} chars)`);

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
setInterval(checkOutgoingQueue, 1000);

// Error handlers
client.on('auth_failure', (msg: string) => {
    log('ERROR', `Authentication failure: ${msg}`);
    process.exit(1);
});

client.on('disconnected', (reason: string) => {
    log('WARN', `WhatsApp disconnected: ${reason}`);

    // Remove ready flag
    const readyFile = path.join(SCRIPT_DIR, '.nuclaw/channels/whatsapp_ready');
    if (fs.existsSync(readyFile)) {
        fs.unlinkSync(readyFile);
    }
});

// Graceful shutdown
process.on('SIGINT', async () => {
    log('INFO', 'Shutting down WhatsApp client...');

    // Remove ready flag
    const readyFile = path.join(SCRIPT_DIR, '.nuclaw/channels/whatsapp_ready');
    if (fs.existsSync(readyFile)) {
        fs.unlinkSync(readyFile);
    }

    await client.destroy();
    process.exit(0);
});

process.on('SIGTERM', async () => {
    log('INFO', 'Shutting down WhatsApp client...');

    // Remove ready flag
    const readyFile = path.join(SCRIPT_DIR, '.nuclaw/channels/whatsapp_ready');
    if (fs.existsSync(readyFile)) {
        fs.unlinkSync(readyFile);
    }

    await client.destroy();
    process.exit(0);
});

// Start client
log('INFO', 'Starting WhatsApp client...');
client.initialize();
