/**
 * Canonical Signal chat ID namespacing and envelope normalization
 * (plan.md Contracts §1 & §3).
 *
 * - 1:1 chats:   signal:dm:<aci-uuid> (E.164 fallback only before ACI resolution)
 * - Group chats: signal:group:<base64-group-id>
 */

const DM_PREFIX = "signal:dm:";
const GROUP_PREFIX = "signal:group:";

export function chatIdForDm({ uuid, aci, number } = {}) {
  const id = (aci || uuid || number || "").trim();
  if (!id) return null;
  return `${DM_PREFIX}${id}`;
}

export function chatIdForGroup(groupId) {
  const id = (groupId || "").trim();
  if (!id) return null;
  return `${GROUP_PREFIX}${id}`;
}

export function parseChatId(chatId) {
  if (typeof chatId !== "string") return null;
  if (chatId.startsWith(GROUP_PREFIX)) {
    const groupId = chatId.slice(GROUP_PREFIX.length);
    return groupId ? { kind: "group", groupId } : null;
  }
  if (chatId.startsWith(DM_PREFIX)) {
    const recipient = chatId.slice(DM_PREFIX.length);
    return recipient ? { kind: "dm", recipient } : null;
  }
  return null;
}

function normalizeAttachments(rawAttachments) {
  if (!Array.isArray(rawAttachments) || rawAttachments.length === 0) return [];
  return rawAttachments.map((att) => ({
    id: att.id ?? null,
    mimeType: att.contentType ?? att.mimeType ?? "application/octet-stream",
    filename: att.filename ?? null,
    size: typeof att.size === "number" ? att.size : null,
    width: typeof att.width === "number" ? att.width : null,
    height: typeof att.height === "number" ? att.height : null,
    voiceNote: Boolean(att.voiceNote),
    caption: att.caption ?? null,
  }));
}

function normalizeQuote(rawQuote) {
  if (!rawQuote || typeof rawQuote !== "object") return null;
  return {
    id: rawQuote.id ?? rawQuote.timestamp ?? null,
    author: rawQuote.authorUuid ?? rawQuote.authorAci ?? rawQuote.author ?? rawQuote.authorNumber ?? null,
    text: rawQuote.text ?? null,
  };
}

function normalizeSticker(rawSticker) {
  if (!rawSticker || typeof rawSticker !== "object") return null;
  return {
    packId: rawSticker.packId ?? null,
    stickerId: rawSticker.stickerId ?? null,
  };
}

function normalizeDataContent(data, { chatId, sender, fromMe, timestamp, account }) {
  // Reaction
  if (data.reaction) {
    const r = data.reaction;
    return {
      kind: "reaction",
      account,
      chatId,
      sender,
      fromMe,
      timestamp,
      emoji: r.emoji ?? "",
      targetAuthor: r.targetAuthorUuid ?? r.targetAuthorAci ?? r.targetAuthor ?? r.targetAuthorNumber ?? null,
      targetTimestamp: r.targetSentTimestamp ?? r.targetTimestamp ?? null,
      isRemove: Boolean(r.isRemove),
    };
  }

  // Remote delete
  if (data.remoteDelete) {
    return {
      kind: "delete",
      account,
      chatId,
      sender,
      fromMe,
      timestamp,
      targetTimestamp: data.remoteDelete.timestamp ?? null,
    };
  }

  // Regular message (text, media, quote, sticker, voice note, etc.)
  return {
    kind: "message",
    account,
    chatId,
    sender,
    fromMe,
    timestamp: data.timestamp ?? timestamp,
    text: data.message ?? data.body ?? null,
    quote: normalizeQuote(data.quote),
    attachments: normalizeAttachments(data.attachments),
    sticker: normalizeSticker(data.sticker),
    expiresInSeconds: data.expiresInSeconds ?? 0,
  };
}

/**
 * Normalizes a signal-cli JSON-RPC `receive` notification payload into one or
 * more canonical Peel Signal events.
 */
export function normalizeReceiveParams(params, defaultAccount = null) {
  const envelope = params?.envelope ?? params;
  if (!envelope || typeof envelope !== "object") return [];
  const account = params?.account ?? defaultAccount ?? null;
  const sender = envelope.sourceUuid ?? envelope.sourceAci ?? envelope.source ?? envelope.sourceNumber ?? null;
  const envelopeTs = envelope.timestamp ?? Date.now();
  const out = [];

  // 1. Incoming dataMessage
  if (envelope.dataMessage) {
    const dm = envelope.dataMessage;
    const chatId = dm.groupInfo?.groupId
      ? chatIdForGroup(dm.groupInfo.groupId)
      : chatIdForDm({ aci: envelope.sourceAci, uuid: envelope.sourceUuid, number: envelope.sourceNumber ?? envelope.source });
    if (chatId) {
      out.push(normalizeDataContent(dm, { chatId, sender, fromMe: false, timestamp: envelopeTs, account }));
    }
  }

  // 2. Edit message
  if (envelope.editMessage) {
    const edit = envelope.editMessage;
    const dm = edit.dataMessage ?? {};
    const chatId = dm.groupInfo?.groupId
      ? chatIdForGroup(dm.groupInfo.groupId)
      : chatIdForDm({ aci: envelope.sourceAci, uuid: envelope.sourceUuid, number: envelope.sourceNumber ?? envelope.source });
    if (chatId) {
      out.push({
        kind: "edit",
        account,
        chatId,
        sender,
        fromMe: false,
        timestamp: dm.timestamp ?? envelopeTs,
        targetTimestamp: edit.targetSentTimestamp ?? null,
        text: dm.message ?? dm.body ?? null,
      });
    }
  }

  // 3. Sync message (sent from primary phone or another linked device)
  if (envelope.syncMessage?.sentMessage) {
    const sent = envelope.syncMessage.sentMessage;
    const chatId = sent.groupInfo?.groupId
      ? chatIdForGroup(sent.groupInfo.groupId)
      : chatIdForDm({ aci: sent.destinationAci, uuid: sent.destinationUuid, number: sent.destinationNumber ?? sent.destination });
    if (chatId) {
      out.push(normalizeDataContent(sent, { chatId, sender, fromMe: true, timestamp: sent.timestamp ?? envelopeTs, account }));
    }
  }

  // 4. Receipt message
  if (envelope.receiptMessage) {
    const rec = envelope.receiptMessage;
    const chatId = chatIdForDm({ aci: envelope.sourceAci, uuid: envelope.sourceUuid, number: envelope.sourceNumber ?? envelope.source });
    if (chatId) {
      const receiptType = rec.isRead ? "read" : rec.isViewed ? "viewed" : rec.isDelivery ? "delivery" : (rec.type ?? "delivery");
      out.push({
        kind: "receipt",
        account,
        chatId,
        sender,
        fromMe: false,
        timestamp: rec.when ?? envelopeTs,
        receiptType,
        timestamps: Array.isArray(rec.timestamps) ? rec.timestamps : [],
      });
    }
  }

  // 5. Typing indicator
  if (envelope.typingMessage) {
    const typ = envelope.typingMessage;
    const chatId = typ.groupId
      ? chatIdForGroup(typ.groupId)
      : chatIdForDm({ aci: envelope.sourceAci, uuid: envelope.sourceUuid, number: envelope.sourceNumber ?? envelope.source });
    if (chatId) {
      out.push({
        kind: "typing",
        account,
        chatId,
        sender,
        fromMe: false,
        timestamp: typ.timestamp ?? envelopeTs,
        action: typ.action === "STOPPED" ? "stopped" : "started",
      });
    }
  }

  return out;
}
