package com.hiauhong.textsync.text

import org.json.JSONObject

internal data class DeviceInfo(
    val identifier: String,
    val name: String,
    val model: String,
    val platform: String,
    val version: String,
)

internal sealed class ClientMessage {
    data class Connect(val deviceInfo: DeviceInfo) : ClientMessage()
    data class Draft(val value: String) : ClientMessage()
    /** 输入法把一段 composition 落定后发这个：只让电脑补这一段，不结束整句。 */
    data class Segment(val value: String) : ClientMessage()
    data class Commit(val value: String) : ClientMessage()
}

internal sealed class ServerMessage {
    data class Hello(val serverName: String) : ServerMessage()
    data object Ack : ServerMessage()
    data class Error(val message: String) : ServerMessage()
}

internal fun encodeClientMessage(message: ClientMessage): String {
    val o = JSONObject()
    when (message) {
        is ClientMessage.Connect -> {
            o.put("type", "connect")
            val d = JSONObject()
            d.put("identifier", message.deviceInfo.identifier)
            d.put("name", message.deviceInfo.name)
            d.put("model", message.deviceInfo.model)
            d.put("platform", message.deviceInfo.platform)
            d.put("version", message.deviceInfo.version)
            o.put("deviceInfo", d)
        }
        is ClientMessage.Draft -> {
            o.put("type", "draft")
            o.put("text", message.value)
        }
        is ClientMessage.Segment -> {
            o.put("type", "segment")
            o.put("text", message.value)
        }
        is ClientMessage.Commit -> {
            o.put("type", "commit")
            o.put("text", message.value)
        }
    }
    return o.toString()
}

internal fun parseServerMessage(json: String): ServerMessage {
    val o = JSONObject(json)
    return when (o.getString("type")) {
        "hello" -> ServerMessage.Hello(o.getString("serverName"))
        "ack" -> ServerMessage.Ack
        "error" -> ServerMessage.Error(o.getString("message"))
        else -> error("unknown type")
    }
}
