/*
 * Copyright (C) 2016 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package com.mystyle.purelive.astra

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.ParserException
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.container.NalUnitUtil
import androidx.media3.extractor.AacUtil
import androidx.media3.extractor.AvcConfig
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.HevcConfig
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.TrackOutput
import java.util.Collections

/**
 * An FLV extractor that also understands HEVC video tags.
 *
 * Media3's own [androidx.media3.extractor.flv.FlvExtractor] accepts AVC (codec id 7) only and
 * throws on everything else, so a Douyu HEVC line (`..._4000h.flv`, codec id 12) cannot even be
 * demuxed there. Douyu carries HEVC exactly like AVC: a sequence header tag holding an
 * HEVCDecoderConfigurationRecord followed by length prefixed NAL units, so the AVC code path in
 * this file is the upstream one and the HEVC path reuses it with [HevcConfig].
 *
 * The extractor is used only for lines the provider already identified as HEVC; every other FLV
 * request keeps the stock extractor. Script (metadata) tags are skipped: a live FLV has no seek
 * index worth publishing, and [SeekMap.Unseekable] is the correct map for it.
 */
private const val HEVC_NAL_VPS = 32
private const val HEVC_NAL_SPS = 33
private const val HEVC_NAL_PPS = 34

private fun hevcNalType(nal: ByteArray): Int =
    if (nal.isEmpty()) -1 else (nal[0].toInt() ushr 1) and 0x3F

/** Splits an Annex-B buffer on 3- and 4-byte start codes, trimming the zero
 *  padding a 4-byte code leaves on the tail of the previous unit. */
private fun splitAnnexB(raw: ByteArray): List<ByteArray> {
    val starts = ArrayList<Int>()
    var i = 0
    while (i + 2 < raw.size) {
        if (raw[i] == 0.toByte() && raw[i + 1] == 0.toByte() && raw[i + 2] == 1.toByte()) {
            starts.add(i)
            i += 3
        } else {
            i++
        }
    }
    val out = ArrayList<ByteArray>(starts.size)
    for ((index, start) in starts.withIndex()) {
        val bodyStart = start + 3
        val next = if (index + 1 < starts.size) starts[index + 1] else raw.size
        var end = next
        while (end > bodyStart && raw[end - 1] == 0.toByte()) end--
        if (end > bodyStart) out.add(raw.copyOfRange(bodyStart, end))
    }
    return out
}

/** Strips the 0x000003 emulation-prevention bytes an RBSP carries. */
private fun rbspOf(nal: ByteArray, from: Int): ByteArray {
    val out = java.io.ByteArrayOutputStream(nal.size)
    var zeros = 0
    var i = from
    while (i < nal.size) {
        val b = nal[i].toInt() and 0xFF
        if (zeros >= 2 && b == 0x03) {
            zeros = 0
            i++
            continue
        }
        out.write(b)
        zeros = if (b == 0) zeros + 1 else 0
        i++
    }
    return out.toByteArray()
}

/** Builds the hvcC record Media3 expects from Annex-B parameter sets. */
private fun hevcConfigRecord(vps: ByteArray, sps: ByteArray, pps: ByteArray): ByteArray {
    // Skip the two-byte NAL header, then drop emulation-prevention bytes: an hvcC
    // record stores the plain bit fields, so copying the escaped bytes verbatim
    // decodes as an unknown profile.
    val spsRbsp = rbspOf(sps, minOf(2, sps.size))
    if (spsRbsp.size < 13) {
        throw ParserException.createForMalformedContainer(
            "short HEVC SPS (" + sps.size + " bytes)", null)
    }
    val out = java.io.ByteArrayOutputStream()
    out.write(1)
    // The first RBSP byte holds sps_video_parameter_set_id, max_sub_layers_minus1
    // and the nesting flag; the twelve that follow are general profile_tier_level,
    // exactly what an hvcC record starts with.
    out.write(spsRbsp, 1, 12)
    out.write(0xF0); out.write(0x00)
    out.write(0xFC)
    out.write(0xFD)
    out.write(0xF8)
    out.write(0xF8)
    out.write(0x00); out.write(0x00)
    out.write(0x0F)
    out.write(3)
    for ((type, nal) in listOf(HEVC_NAL_VPS to vps, HEVC_NAL_SPS to sps, HEVC_NAL_PPS to pps)) {
        out.write(0x80 or type)
        out.write(0x00); out.write(0x01)
        out.write((nal.size shr 8) and 0xFF); out.write(nal.size and 0xFF)
        out.write(nal, 0, nal.size)
    }
    return out.toByteArray()
}

/** Reads raw bits and Exp-Golomb codes out of an HEVC RBSP. */
private class BitReader(private val data: ByteArray) {
    private var bitPos = 0

    fun bit(): Int {
        val value = (data[bitPos ushr 3].toInt() ushr (7 - (bitPos and 7))) and 1
        bitPos++
        return value
    }

    fun skip(count: Int) { bitPos += count }

    fun bits(count: Int): Int {
        var value = 0
        repeat(count) { value = (value shl 1) or bit() }
        return value
    }

    fun ue(): Int {
        var zeros = 0
        while (bit() == 0) {
            zeros++
            if (zeros > 31) {
                throw ParserException.createForMalformedContainer("bad HEVC ue(v)", null)
            }
        }
        return ((1 shl zeros) - 1) + if (zeros == 0) 0 else bits(zeros)
    }
}

/**
 * Coded picture size taken from an HEVC SPS RBSP (NAL header already stripped).
 *
 * A Format that carries no width and height reaches MediaCodec.configure() as a
 * zero-sized video format and is rejected there, which the loader reports as 4001
 * DECODING_FAILED for both the hardware and the software decoder. The stream has
 * no other place to get the size from, so it is read out of the parameter set.
 */
private fun hevcSpsSize(spsRbsp: ByteArray): Pair<Int, Int> {
    if (spsRbsp.size < 16) {
        throw ParserException.createForMalformedContainer("short HEVC SPS", null)
    }
    val reader = BitReader(spsRbsp)
    reader.skip(4)                           // sps_video_parameter_set_id
    val maxSubLayersMinus1 = reader.bits(3)  // sps_max_sub_layers_minus1
    reader.skip(1)                           // sps_temporal_id_nesting_flag
    reader.skip(96)                          // general profile_tier_level
    val profilePresent = BooleanArray(maxSubLayersMinus1)
    val levelPresent = BooleanArray(maxSubLayersMinus1)
    for (i in 0 until maxSubLayersMinus1) {
        profilePresent[i] = reader.bit() == 1
        levelPresent[i] = reader.bit() == 1
    }
    if (maxSubLayersMinus1 > 0) {
        for (i in maxSubLayersMinus1 until 8) reader.skip(2)  // reserved_zero_2bits
    }
    for (i in 0 until maxSubLayersMinus1) {
        if (profilePresent[i]) reader.skip(88)
        if (levelPresent[i]) reader.skip(8)
    }
    reader.ue()                              // sps_seq_parameter_set_id
    if (reader.ue() == 3) reader.skip(1)      // chroma_format_idc == 3, plus the plane flag
    // pic_width/height_in_luma_samples are u(16), not ue(v). Reading them as
    // exp-Golomb returned 1920x1024 for a 1080p line, and a format whose size
    // disagrees with the bitstream makes the decoder lay out the wrong surface.
    val width = reader.bits(16)
    val height = reader.bits(16)
    return width to height
}

class FlvHevcExtractor : Extractor {

    private val scratch = ParsableByteArray(4)
    private val headerBuffer = ParsableByteArray(FLV_HEADER_SIZE)
    private val tagHeaderBuffer = ParsableByteArray(FLV_TAG_HEADER_SIZE)
    private val tagData = ParsableByteArray()

    private var extractorOutput: ExtractorOutput? = null
    private var state = STATE_READING_FLV_HEADER
    private var outputFirstSample = false
    private var bytesToNextTagHeader = 0
    private var tagType = 0
    private var tagDataSize = 0
    private var tagTimestampUs = 0L
    /// The first tag time of the session. Huya's live tags carry a wall clock
    /// (39.9 s on the reference line), not a media clock, so every sample would
    /// otherwise sit decades of milliseconds after zero: the player waits for a
    /// position that far ahead, which shows as a frozen first frame and no audio.
    /// Media3's own FLV extractor shifts this with a TimestampAdjuster; do the same.
    private var baseTimestampUs = C.TIME_UNSET
    private var outputSeekMap = false
    private var audioReader: AudioReader? = null
    private var videoReader: VideoReader? = null

    init {
        state = STATE_READING_FLV_HEADER
    }

    override fun sniff(input: ExtractorInput): Boolean {
        input.peekFully(scratch.data, 0, 3)
        scratch.setPosition(0)
        if (scratch.readUnsignedInt24() != FLV_TAG) return false
        input.peekFully(scratch.data, 0, 2)
        scratch.setPosition(0)
        if ((scratch.readUnsignedShort() and 0xFA) != 0) return false
        input.peekFully(scratch.data, 0, 4)
        scratch.setPosition(0)
        val dataOffset = scratch.readInt()
        input.resetPeekPosition()
        input.advancePeekPosition(dataOffset)
        input.peekFully(scratch.data, 0, 4)
        scratch.setPosition(0)
        return scratch.readInt() == 0
    }

    override fun init(output: ExtractorOutput) {
        extractorOutput = output
    }

    override fun seek(position: Long, timeUs: Long) {
        if (position == 0L) {
            state = STATE_READING_FLV_HEADER
            outputFirstSample = false
        } else {
            state = STATE_READING_TAG_HEADER
        }
        bytesToNextTagHeader = 0
        videoReader?.seek()
        audioReader?.seek()
    }

    override fun release() {
        // Nothing to release.
    }

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        checkNotNull(extractorOutput)
        while (true) {
            when (state) {
                STATE_READING_FLV_HEADER -> if (!readFlvHeader(input)) return Extractor.RESULT_END_OF_INPUT
                STATE_SKIPPING_TO_TAG_HEADER -> skipToTagHeader(input)
                STATE_READING_TAG_HEADER -> if (!readTagHeader(input)) return Extractor.RESULT_END_OF_INPUT
                STATE_READING_TAG_DATA -> if (readTagData(input)) return Extractor.RESULT_CONTINUE
                else -> throw IllegalStateException()
            }
        }
    }

    private fun readFlvHeader(input: ExtractorInput): Boolean {
        if (!input.readFully(headerBuffer.data, 0, FLV_HEADER_SIZE, true)) return false
        val output = checkNotNull(extractorOutput)
        headerBuffer.setPosition(0)
        headerBuffer.skipBytes(4)
        headerBuffer.skipBytes(1)                 // flags: not reliable, see below
        // The header flags cannot be trusted on this edge. tx.flv.huya.com
        // answers the HEVC (imgplus) rendition with flags 0x01 - video only -
        // while the tags that follow still carry a full AAC track: 179 audio
        // tags in the first 600 KB of room 13579. Declaring the tracks from
        // those flags dropped every audio tag, and the room played with a
        // picture and no sound. Both tracks are always declared; a track that
        // never receives a tag simply ends up with no format, which no track
        // selector picks.
        if (audioReader == null) {
            audioReader = AudioReader(output.track(TAG_TYPE_AUDIO, C.TRACK_TYPE_AUDIO))
        }
        if (videoReader == null) {
            videoReader = VideoReader(output.track(TAG_TYPE_VIDEO, C.TRACK_TYPE_VIDEO))
        }
        output.endTracks()
        bytesToNextTagHeader = headerBuffer.readInt() - FLV_HEADER_SIZE + 4
        state = STATE_SKIPPING_TO_TAG_HEADER
        return true
    }

    private fun skipToTagHeader(input: ExtractorInput) {
        input.skipFully(bytesToNextTagHeader)
        bytesToNextTagHeader = 0
        state = STATE_READING_TAG_HEADER
    }

    private fun readTagHeader(input: ExtractorInput): Boolean {
        if (!input.readFully(tagHeaderBuffer.data, 0, FLV_TAG_HEADER_SIZE, true)) return false
        tagHeaderBuffer.setPosition(0)
        tagType = tagHeaderBuffer.readUnsignedByte()
        tagDataSize = tagHeaderBuffer.readUnsignedInt24()
        tagTimestampUs = tagHeaderBuffer.readUnsignedInt24().toLong()
        tagTimestampUs = ((tagHeaderBuffer.readUnsignedByte().toLong() shl 24) or
            tagTimestampUs) * 1000L
        tagHeaderBuffer.skipBytes(3)
        state = STATE_READING_TAG_DATA
        return true
    }

    private fun readTagData(input: ExtractorInput): Boolean {
        var consumed = true
        var sampleOutput = false
        if (baseTimestampUs == C.TIME_UNSET) baseTimestampUs = tagTimestampUs
        val timeUs = (tagTimestampUs - baseTimestampUs).coerceAtLeast(0L)
        val video = videoReader
        val audio = audioReader
        if (tagType == TAG_TYPE_AUDIO && audio != null) {
            publishSeekMap()
            sampleOutput = audio.consume(readTagBody(input), timeUs)
        } else if (tagType == TAG_TYPE_VIDEO && video != null) {
            publishSeekMap()
            sampleOutput = video.consume(readTagBody(input), timeUs)
        } else {
            input.skipFully(tagDataSize)
            consumed = false
        }
        if (!outputFirstSample && sampleOutput) outputFirstSample = true
        bytesToNextTagHeader = 4
        state = STATE_SKIPPING_TO_TAG_HEADER
        return consumed
    }

    private fun readTagBody(input: ExtractorInput): ParsableByteArray {
        // A live FLV tag is at most a few hundred kilobytes. Anything far larger is a
        // misread container, and allocating for it here would be an out of memory crash
        // on the loading thread rather than a recoverable parse error.
        if (tagDataSize > MAX_TAG_SIZE) {
            throw ParserException.createForMalformedContainer(
                "FLV tag of " + tagDataSize + " bytes", null)
        }
        if (tagDataSize > tagData.capacity()) {
            tagData.reset(ByteArray(maxOf(tagData.capacity() * 2, tagDataSize)), 0)
        } else {
            tagData.setPosition(0)
        }
        tagData.setLimit(tagDataSize)
        input.readFully(tagData.data, 0, tagDataSize)
        return tagData
    }

    private fun publishSeekMap() {
        if (outputSeekMap) return
        checkNotNull(extractorOutput).seekMap(SeekMap.Unseekable(C.TIME_UNSET))
        outputSeekMap = true
    }

    private class VideoReader(private val output: TrackOutput) {

        private val nalStartCode = ParsableByteArray(NalUnitUtil.NAL_START_CODE)
        private val nalLength = ParsableByteArray(4)
        private var nalUnitLengthFieldLength = 0
        private var hasOutputFormat = false
        private var hasOutputKeyframe = false
        private var frameType = 0
        /// Set when the sequence header arrived as Annex-B, which is how Huya's
        /// HEVC lines send it. Samples then need the same conversion.
        private var annexB = false
        private var measuredFromUs = C.TIME_UNSET
        private var measuredCount = 0

        fun seek() {
            hasOutputKeyframe = false
            measuredFromUs = C.TIME_UNSET
            measuredCount = 0
        }

        /// Derives the frame rate from the tag clock over the first two seconds
        /// and keeps it for the next stream: a live line has no header field for
        /// this, and the value has to be known before the codec is configured.
        private fun measure(timeUs: Long) {
            if (measuredFromUs == C.TIME_UNSET) {
                measuredFromUs = timeUs
                measuredCount = 1
                return
            }
            measuredCount++
            if (measuredCount != 120) return
            val span = timeUs - measuredFromUs
            if (span <= 0) return
            val rate = (measuredCount - 1) * 1_000_000f / span
            if (rate >= 10f && rate <= 120f) FlvHevcExtractor.learnedFrameRate = rate
        }

        fun consume(data: ParsableByteArray, timeUs: Long): Boolean {
            val header = data.readUnsignedByte()
            frameType = (header shr 4) and 0x0F
            val codec = header and 0x0F
            if (codec != VIDEO_CODEC_AVC && codec != VIDEO_CODEC_HEVC) {
                throw ParserException.createForMalformedContainer(
                    "Unsupported FLV video codec " + codec, null)
            }
            if (frameType == VIDEO_FRAME_VIDEO_INFO) return false
            val packetType = data.readUnsignedByte()
            val compositionTimeMs = data.readInt24().toLong()
            val sampleTimeUs = timeUs + compositionTimeMs * 1000L
            if (packetType == PACKET_TYPE_SEQUENCE_HEADER) {
                if (hasOutputFormat) return false
                val left = data.bytesLeft()
                if (left <= 0) throw ParserException.createForMalformedContainer(
                    "empty FLV video sequence header", null)
                val raw = ByteArray(left)
                data.readBytes(raw, 0, left)
                // Huya's HEVC lines carry the configuration as Annex-B (start codes
                // around VPS/SPS/PPS) rather than the hvcC record HevcConfig reads,
                // and their samples are Annex-B too. HevcConfig answers that with a
                // bare IllegalArgumentException, so it is translated here instead.
                if (codec == VIDEO_CODEC_HEVC && raw.isNotEmpty() && raw[0] == 0.toByte()) {
                    val nalus = splitAnnexB(raw)
                    val vps = nalus.firstOrNull { hevcNalType(it) == HEVC_NAL_VPS }
                    val sps = nalus.firstOrNull { hevcNalType(it) == HEVC_NAL_SPS }
                    val pps = nalus.firstOrNull { hevcNalType(it) == HEVC_NAL_PPS }
                    if (vps == null || sps == null || pps == null) {
                        throw ParserException.createForMalformedContainer(
                            "Annex-B HEVC config without VPS/SPS/PPS (" + nalus.size + " NAL)",
                            null)
                    }
                    annexB = true
                    nalUnitLengthFieldLength = 4
                    val (width, height) = hevcSpsSize(rbspOf(sps, minOf(2, sps.size)))
                    // Only trust a size that could plausibly be a frame. A wrong
                    // hint is worse than none: the decoder reads the real size
                    // from the SPS it was configured with either way.
                    val sized = width in 16..8192 && height in 16..8192
                    // 60 is the rate these Huya HEVC lines run at, so it is the
                    // right first guess; every later stream in the process uses
                    // the rate measured above instead.
                    val frameRate = FlvHevcExtractor.learnedFrameRate.takeIf { it >= 10f } ?: 60f
                    output.format(Format.Builder()
                        .setContainerMimeType(MimeTypes.VIDEO_FLV)
                        .setSampleMimeType(MimeTypes.VIDEO_H265)
                        .apply { if (sized) setWidth(width).setHeight(height) }
                        .setFrameRate(frameRate)
                        .setPixelWidthHeightRatio(1f)
                        .setInitializationData(listOf(annexBParameterSets(vps, sps, pps)))
                        .build())
                    hasOutputFormat = true
                    return false
                }
                val sequence = ParsableByteArray(raw)
                val builder = Format.Builder().setContainerMimeType(MimeTypes.VIDEO_FLV)
                // Media3's config parsers raise a bare IllegalArgumentException on a
                // truncated or non-conforming record. On the loading thread that reaches
                // PlaybackException as IO_UNSPECIFIED with no message, which says nothing
                // about the real cause, so it is reported as a container problem instead.
                try {
                    if (codec == VIDEO_CODEC_HEVC) {
                        val config = HevcConfig.parse(sequence)
                        nalUnitLengthFieldLength = config.nalUnitLengthFieldLength
                        builder
                            .setSampleMimeType(MimeTypes.VIDEO_H265)
                            .setCodecs(config.codecs)
                            .setInitializationData(config.initializationData)
                        // A zero means the SPS could not be read; handing that to the
                        // decoder produces a format no codec accepts.
                        if (config.width > 0 && config.height > 0) {
                            builder.setWidth(config.width).setHeight(config.height)
                        }
                        if (config.pixelWidthHeightRatio > 0f) {
                            builder.setPixelWidthHeightRatio(config.pixelWidthHeightRatio)
                        }
                    } else {
                        val config = AvcConfig.parse(sequence)
                        nalUnitLengthFieldLength = config.nalUnitLengthFieldLength
                        builder
                            .setSampleMimeType(MimeTypes.VIDEO_H264)
                            .setCodecs(config.codecs)
                            .setInitializationData(config.initializationData)
                        if (config.width > 0 && config.height > 0) {
                            builder.setWidth(config.width).setHeight(config.height)
                        }
                        if (config.pixelWidthHeightRatio > 0f) {
                            builder.setPixelWidthHeightRatio(config.pixelWidthHeightRatio)
                        }
                    }
                } catch (e: ParserException) {
                    throw e
                } catch (e: RuntimeException) {
                    throw ParserException.createForMalformedContainer(
                        "FLV video sequence header: " + e.javaClass.simpleName +
                            (e.message?.let { ": " + it } ?: ""), e)
                }
                output.format(builder.build())
                hasOutputFormat = true
                return false
            }
            if (packetType != PACKET_TYPE_NALU || !hasOutputFormat) return false
            // Huya's HEVC tags reorder by up to ten frames: the tag clock (DTS)
            // steps by 16-17 ms or 33-34 ms while the composition time adds the
            // display offset. Samples still enter in tag order - that is decode
            // order - but they are stamped with the presentation time, which is
            // what the renderer compares against the audio clock.
            if (annexB) {
                return emitOriginal(data, timeUs, sampleTimeUs, frameType == VIDEO_FRAME_KEYFRAME)
            }
            if (nalUnitLengthFieldLength !in 1..4) return false
            val isKeyframe = frameType == VIDEO_FRAME_KEYFRAME
            if (!hasOutputKeyframe && !isKeyframe) return false
            val nalLengthData = nalLength.data
            nalLengthData[0] = 0
            nalLengthData[1] = 0
            nalLengthData[2] = 0
            val diff = 4 - nalUnitLengthFieldLength
            var bytesWritten = 0
            while (data.bytesLeft() > 0) {
                // A tag whose declared NALU sizes overrun the body is a broken
                // container, not a sample: reading past it used to hand the sample
                // queue a length it could not satisfy, which came back as an
                // IllegalArgumentException on the loading thread.
                if (data.bytesLeft() < nalUnitLengthFieldLength) break
                data.readBytes(nalLength.data, diff, nalUnitLengthFieldLength)
                nalLength.setPosition(0)
                val size = nalLength.readUnsignedIntToInt()
                if (size <= 0) break
                if (size > data.bytesLeft()) throw ParserException.createForMalformedContainer(
                    "FLV NALU of " + size + " bytes with " + data.bytesLeft() + " left", null)
                nalStartCode.setPosition(0)
                output.sampleData(nalStartCode, 4)
                bytesWritten += 4
                output.sampleData(data, size)
                bytesWritten += size
            }
            if (bytesWritten == 0) return false
            output.sampleMetadata(
                sampleTimeUs, if (isKeyframe) C.BUFFER_FLAG_KEY_FRAME else 0, bytesWritten, 0, null)
            hasOutputKeyframe = true
            return true
        }

        /// One FLV video tag of an Annex-B line is one access unit: the start codes
        /// become four-byte lengths, so the sample matches the hvcC record the
        /// decoder was configured with.
        /// VPS/SPS/PPS as one Annex-B blob, start codes kept.
        ///
        /// Both decoders on the reference device rejected the hvcC record at
        /// configure time (c2.mtk.hevc.decoder answered 0x80000000,
        /// c2.android.hevc.decoder answered 0xe), so the record is not the shape
        /// this platform expects. The C2 HEVC decoder parses csd-0 either way:
        /// a leading 0x01 means an hvcC record, anything else is read as
        /// parameter sets separated by start codes.
        private fun annexBParameterSets(vps: ByteArray, sps: ByteArray, pps: ByteArray): ByteArray {
            val out = java.io.ByteArrayOutputStream(vps.size + sps.size + pps.size + 12)
            for (nal in listOf(vps, sps, pps)) {
                out.write(0); out.write(0); out.write(0); out.write(1)
                out.write(nal, 0, nal.size)
            }
            return out.toByteArray()
        }

        /// Passes the tag through untouched: this line is Annex-B end to end.
        ///
        /// The sample carries its presentation time, not the tag time. These
        /// tags reorder by up to ten frames, so the tag clock (decode time)
        /// sits below the moment the frame is meant to be shown: a sample
        /// stamped 0-330 ms early reads as already late against the audio
        /// clock and the renderer drops it. Room 13579 on c2.mtk.hevc.decoder
        /// held 23.05 fps against a 29.97 fps stream that way. The same
        /// decoder plays a 2560x1440 HEVC line at 59.96 fps with no dropped
        /// frame once the stamp is the presentation time, so the frame rate is
        /// measured from the tag clock while the queue gets the display clock.
        private fun emitOriginal(
            data: ParsableByteArray,
            tagTimeUs: Long,
            presentationTimeUs: Long,
            isKeyframe: Boolean,
        ): Boolean {
            if (!hasOutputKeyframe && !isKeyframe) return false
            val left = data.bytesLeft()
            if (left <= 0) return false
            // Hand the tag body straight to the queue. Copying it into a fresh
            // array first meant two allocations per access unit, including one
            // the size of an I-frame, and at 60 fps the resulting GC pauses are
            // themselves a source of dropped frames.
            output.sampleData(data, left)
            output.sampleMetadata(presentationTimeUs.coerceAtLeast(0L),
                if (isKeyframe) C.BUFFER_FLAG_KEY_FRAME else 0, left, 0, null)
            hasOutputKeyframe = true
            measure(tagTimeUs)
            return true
        }

        private fun emitAnnexB(data: ParsableByteArray, sampleTimeUs: Long, isKeyframe: Boolean): Boolean {
            if (!hasOutputKeyframe && !isKeyframe) return false
            val left = data.bytesLeft()
            if (left <= 0) return false
            val raw = ByteArray(left)
            data.readBytes(raw, 0, left)
            val nalus = splitAnnexB(raw)
            if (nalus.isEmpty()) return false
            var total = 0
            for (nal in nalus) total += 4 + nal.size
            val out = ByteArray(total)
            var at = 0
            for (nal in nalus) {
                val size = nal.size
                out[at] = (size ushr 24).toByte()
                out[at + 1] = (size ushr 16).toByte()
                out[at + 2] = (size ushr 8).toByte()
                out[at + 3] = size.toByte()
                System.arraycopy(nal, 0, out, at + 4, size)
                at += 4 + size
            }
            output.sampleData(ParsableByteArray(out), total)
            output.sampleMetadata(sampleTimeUs,
                if (isKeyframe) C.BUFFER_FLAG_KEY_FRAME else 0, total, 0, null)
            hasOutputKeyframe = true
            return true
        }
    }

    private class AudioReader(private val output: TrackOutput) {

        private var hasOutputFormat = false
        private var audioFormat = 0

        fun seek() {
            // Audio tags carry no state across a seek.
        }

        fun consume(data: ParsableByteArray, timeUs: Long): Boolean {
            val header = data.readUnsignedByte()
            audioFormat = (header shr 4) and 0x0F
            when (audioFormat) {
                AUDIO_FORMAT_MP3 -> {
                    val sampleRate = AUDIO_SAMPLING_RATE_TABLE[(header shr 2) and 0x03]
                    output.format(Format.Builder()
                        .setContainerMimeType(MimeTypes.VIDEO_FLV)
                        .setSampleMimeType(MimeTypes.AUDIO_MPEG)
                        .setChannelCount(1)
                        .setSampleRate(sampleRate)
                        .build())
                    val size = data.bytesLeft()
                    output.sampleData(data, size)
                    output.sampleMetadata(timeUs, C.BUFFER_FLAG_KEY_FRAME, size, 0, null)
                    hasOutputFormat = true
                    return true
                }
                AUDIO_FORMAT_ALAW, AUDIO_FORMAT_ULAW -> {
                    val mime = if (audioFormat == AUDIO_FORMAT_ALAW) MimeTypes.AUDIO_ALAW
                    else MimeTypes.AUDIO_MLAW
                    output.format(Format.Builder()
                        .setContainerMimeType(MimeTypes.VIDEO_FLV)
                        .setSampleMimeType(mime)
                        .setChannelCount(1)
                        .setSampleRate(8000)
                        .build())
                    val size = data.bytesLeft()
                    output.sampleData(data, size)
                    output.sampleMetadata(timeUs, C.BUFFER_FLAG_KEY_FRAME, size, 0, null)
                    hasOutputFormat = true
                    return true
                }
                AUDIO_FORMAT_AAC -> {
                    val packetType = data.readUnsignedByte()
                    if (packetType == AAC_PACKET_TYPE_SEQUENCE_HEADER && !hasOutputFormat) {
                        val config = ByteArray(data.bytesLeft())
                        data.readBytes(config, 0, config.size)
                        val aac = AacUtil.parseAudioSpecificConfig(config)
                        output.format(Format.Builder()
                            .setContainerMimeType(MimeTypes.VIDEO_FLV)
                            .setSampleMimeType(MimeTypes.AUDIO_AAC)
                            .setCodecs(aac.codecs)
                            .setChannelCount(aac.channelCount)
                            .setSampleRate(aac.sampleRateHz)
                            .setInitializationData(Collections.singletonList(config))
                            .build())
                        hasOutputFormat = true
                            return false
                    }
                    if (!hasOutputFormat) return false
                    val size = data.bytesLeft()
                    output.sampleData(data, size)
                    output.sampleMetadata(timeUs, C.BUFFER_FLAG_KEY_FRAME, size, 0, null)
                    return true
                }
                else -> throw ParserException.createForMalformedContainer(
                    "Unsupported FLV audio format " + audioFormat, null)
            }
        }
    }

    companion object {

        private const val STATE_READING_FLV_HEADER = 1
        private const val STATE_SKIPPING_TO_TAG_HEADER = 2
        private const val STATE_READING_TAG_HEADER = 3
        private const val STATE_READING_TAG_DATA = 4

        private const val MAX_TAG_SIZE = 8 * 1024 * 1024
        private const val FLV_HEADER_SIZE = 9
        private const val FLV_TAG_HEADER_SIZE = 11

        private const val TAG_TYPE_AUDIO = 8
        private const val TAG_TYPE_VIDEO = 9

        private const val FLV_TAG = 0x00464c56

        private const val VIDEO_CODEC_AVC = 7
        private const val VIDEO_CODEC_HEVC = 12

        private const val VIDEO_FRAME_KEYFRAME = 1
        private const val VIDEO_FRAME_VIDEO_INFO = 5

        private const val PACKET_TYPE_SEQUENCE_HEADER = 0
        private const val PACKET_TYPE_NALU = 1

        private const val AUDIO_FORMAT_MP3 = 2
        private const val AUDIO_FORMAT_ALAW = 7
        private const val AUDIO_FORMAT_ULAW = 8
        private const val AUDIO_FORMAT_AAC = 10

        private const val AAC_PACKET_TYPE_SEQUENCE_HEADER = 0

        /// Frame rate measured from the tag clock of the previous stream in this
        /// process, in fps. An FLV header carries no frame rate, so without this
        /// Media3 sizes the codec for 30 fps (its fallback when format.frameRate
        /// is unset) while a Huya 265 line runs at 60, and the decoder is asked
        /// for half the throughput it needs.
        private var learnedFrameRate = 0f

        private val AUDIO_SAMPLING_RATE_TABLE = intArrayOf(5512, 11025, 22050, 44100)
    }
}

/** Serves [FlvHevcExtractor] for the FLV lines a provider declared as HEVC. */
object FlvHevcExtractorsFactory : ExtractorsFactory {
    override fun createExtractors(): Array<Extractor> = arrayOf(FlvHevcExtractor())
}
