package com.landrop.app.network

import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.IOException
import java.net.Socket

object FrameType {
    const val JSON: Byte = 0x01
    const val DATA: Byte = 0x02
}

class FramedSocket(val socket: Socket) : AutoCloseable {
    private val input = DataInputStream(BufferedInputStream(socket.getInputStream(), 256 * 1024))
    private val output = DataOutputStream(BufferedOutputStream(socket.getOutputStream(), 256 * 1024))
    private val maxFrameBytes = 8 * 1024 * 1024

    @Synchronized
    fun sendJson(obj: JSONObject) {
        val bytes = obj.toString().toByteArray(Charsets.UTF_8)
        sendFrame(FrameType.JSON, bytes, bytes.size)
    }

    @Synchronized
    fun sendDataChunk(buffer: ByteArray, length: Int) {
        sendFrame(FrameType.DATA, buffer, length)
    }

    @Synchronized
    private fun sendFrame(type: Byte, data: ByteArray, length: Int) {
        output.writeByte(type.toInt())
        output.writeInt(length)
        if (length > 0) {
            output.write(data, 0, length)
        }
        output.flush()
    }

    fun readFrame(): Pair<Byte, ByteArray> {
        val type = input.readByte()
        val length = input.readInt()
        if (length < 0 || length > maxFrameBytes) {
            throw IOException("Invalid frame length: $length")
        }
        val payload = ByteArray(length)
        if (length > 0) {
            input.readFully(payload)
        }
        return type to payload
    }

    fun readJson(): JSONObject {
        val (type, payload) = readFrame()
        if (type != FrameType.JSON) {
            throw IOException("Expected JSON frame, got type $type")
        }
        return JSONObject(String(payload, Charsets.UTF_8))
    }

    override fun close() {
        runCatching { socket.close() }
    }
}

object PathSanitizer {
    fun sanitizeRelativePath(raw: String?, fallbackName: String): List<String> {
        val normalized = (raw ?: "").replace("\\", "/")
        val parts = normalized.split("/")
            .map { it.trim() }
            .filter { it.isNotEmpty() && it != "." && it != ".." }
        if (parts.isEmpty()) {
            val clean = fallbackName.replace("/", "_").replace("\\", "_").ifBlank { "unnamed_file" }
            return listOf(clean)
        }
        return parts
    }
}

class LanDropException(message: String) : IOException(message)
