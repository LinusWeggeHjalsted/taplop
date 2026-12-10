//! Audio subsystem of the raylib backend: the layered-cue sound caches
//! (base one-shots + skill/action/item layers, each sound a VOICE POOL of
//! raylib aliases so rapid re-triggers overlap instead of restarting one
//! buffer) and the ambient-music intensity stack. The backend keeps thin
//! wrappers over `init`/`deinit`/`playSounds`/`updateMusic` so the
//! duck-typed interface main.zig drives is unchanged. Layer-path building
//! uses fixed stack buffers (paths are short and bounded - no arena
//! dependency). See DESIGN → Audio.

const std = @import("std");
const rl = @import("raylib");
const types = @import("../types.zig");
const input = @import("../input.zig");

/// Upper bound on probed music intensity layers - the shared constant lives
/// in types.zig (`types.max_music_layers`); see DESIGN → Audio (layered
/// music).
const max_music_layers = types.max_music_layers;

/// The intensity-layer fade duration (volume-lerp time constant, real
/// microseconds): aggro/death transitions crossfade instead of hard-cutting.
/// See DESIGN → Audio (layered music).
const music_fade_microseconds: u64 = 1_000_000;

/// Diagnostics sink for load-time warnings: the caller passes a function that
/// appends the (already formatted, newline-terminated) message to its log
/// - the backend wires this to its diagnostics append so the music phase-lock warning
/// reaches logs/diagnostics.txt. The context is the sink's receiver.
pub const DiagnosticsSink = *const fn (context: ?*anyopaque, message: []const u8) void;

/// One ambient-music stream layer (see `Audio.music_layers`).
/// `volume` is the lerped TIER-level volume (0..1); the music/master
/// settings scaling is applied at setMusicVolume time each frame.
const MusicLayer = struct {
    stream: rl.Music,
    data: []const u8,
    volume: f32,
};

/// Upper bound on playback voices per cached sound. The pool size is
/// derived from each sound's own duration (`voiceCountFor`); the clamp
/// only matters for long samples under sustained 40ms re-triggers - a
/// rate only the repeat-whitelisted actions (undo/redo/skip, error
/// scroll) reach, and their layers are short. 8 voices covers ~320ms at
/// the key-repeat interval.
const max_sound_voices: usize = 8;

/// One cached sound's playback voices. raylib plays each `Sound` as a
/// SINGLE voice - `PlaySound` on a still-playing sound restarts its
/// buffer from sample 0 - so without a pool, a re-trigger inside the
/// sample's own duration (the 40ms synthetic key repeat against a 137ms
/// sample, say) chops every play into its onset. `voices[0]` owns the
/// sample data (unloaded with `unloadSound`); `voices[1..]` are aliases -
/// own buffer, shared data (unloaded with `unloadSoundAlias`, before the
/// owner). `next` is the round-robin index `playVoices` advances per
/// play. See DESIGN → Audio.
const SoundVoices = struct {
    voices: []rl.Sound,
    next: usize = 0,
};

/// The voice count for a loaded sound: enough that a re-trigger at the
/// game's fastest cue rate (the synthetic key repeat interval) always
/// finds a voice whose previous play has finished - `ceil(duration /
/// interval) + 1` (one voice of headroom), clamped by
/// `max_sound_voices`. The zero guard only avoids a division by zero -
/// callers check validity before sizing.
fn voiceCountFor(sound: rl.Sound) usize {
    const sample_rate: u64 = sound.stream.sampleRate;
    const frame_count: u64 = sound.frameCount;
    if (sample_rate == 0 or frame_count == 0) return 2;
    const duration_microseconds = frame_count * std.time.us_per_s / sample_rate;
    const repeat_interval = input.key_repeat_interval_microseconds;
    const wanted = (duration_microseconds + repeat_interval - 1) / repeat_interval + 1;
    return @min(wanted, max_sound_voices);
}

/// Play the next voice round-robin and advance the pool index, so
/// overlapping plays of one sample spread across the pool instead of
/// restarting a single buffer. The sfx volume is set per play on the
/// voice about to sound.
fn playVoices(voices: *SoundVoices, volume: f32) void {
    const sound = voices.voices[voices.next];
    rl.setSoundVolume(sound, volume);
    rl.playSound(sound);
    voices.next = (voices.next + 1) % voices.voices.len;
}

/// The tier-level volume of music intensity layer `index` (1-based) while
/// active - descending so a full stack never drowns the base track. The
/// table covers more tiers than any realistic stem set; the last entry is
/// the floor for anything beyond. See DESIGN → Audio (layered music).
fn musicLayerVolume(layer_index: usize) f32 {
    const tier_volumes = [_]f32{ 0.8, 0.65, 0.5, 0.4, 0.3, 0.25, 0.2, 0.15 };
    return if (layer_index <= tier_volumes.len)
        tier_volumes[layer_index - 1]
    else
        tier_volumes[tier_volumes.len - 1];
}

/// Path scratch: every audio path is "assets/audio/..." + an enum tag +
/// a suffix, far below 128 bytes. Stack-allocated per call - the file
/// source only reads the slice during the call.
const path_buffer_size = 128;

pub const Audio = struct {
    allocator: std.mem.Allocator,
    /// Unified file source for audio bytes (embedded map / persistent dir).
    file_source: *const @import("../file_source.zig").FileSource,

    /// One-shot sound effects, one per `SoundId`, loaded via
    /// `loadWaveFromMemory` + `loadSoundFromWave` from the file source.
    /// Missing audio is a normal in-progress state (like missing sprites) ->
    /// cache null and skip play. See DESIGN → Audio.
    sound_cache: std.AutoHashMapUnmanaged(types.SoundId, ?SoundVoices) = .empty,
    /// Skill layer sounds (the specific half of a skill cue), keyed by
    /// `SkillId`, resolved from `assets/audio/sfx/skills/<id>_layer`. Unlike
    /// `sound_cache`, MISSES ARE NOT CACHED - a layer file dropped into
    /// the persistent dir mid-session is picked up by the next cast, no
    /// relaunch (the sound-designer iteration loop). See DESIGN → Audio
    /// (layered cues).
    skill_layer_cache: std.AutoHashMapUnmanaged(types.SkillId, SoundVoices) = .empty,
    /// Action layer sounds (the specific half of a button cue), keyed by
    /// `Action`, resolved from `assets/audio/sfx/buttons/<action>_layer`.
    /// Same miss-not-cached discipline as `skill_layer_cache`.
    action_layer_cache: std.AutoHashMapUnmanaged(types.Action, SoundVoices) = .empty,
    /// Item-action layer sounds (equip / salvage / learn_skill), keyed by
    /// `ItemActionSound`, resolved from `assets/audio/sfx/items/<tag>_layer`.
    /// Same miss-not-cached discipline as `skill_layer_cache`.
    item_layer_cache: std.AutoHashMapUnmanaged(types.ItemActionSound, SoundVoices) = .empty,
    /// The ambient-music stream stack: index 0 = the base track (always
    /// on), 1..N = the intensity layers (`ambient_layer_1..N` - one per
    /// active enemy, played while the projected active count >= the layer
    /// index; see DESIGN → Audio - layered music). Loaded generically at
    /// init: layers are probed until the first missing file, so new stems
    /// are a pure asset drop - the stack extends without code changes.
    /// All layers must be IDENTICAL-LENGTH, sample-aligned loops (raylib
    /// loops each stream independently - only exact-equal lengths keep
    /// them phase-locked; a mismatch is reported to the diagnostics sink at
    /// load). Empty when audio isn't ready or the base asset is missing.
    music_layers: []MusicLayer = &.{},
    /// Whether `init` succeeded in opening the audio device. If false,
    /// all methods no-op (the game runs silent, never crashes).
    audio_ready: bool = false,

    /// Open the audio device and load all sfx + the music stream from the
    /// file source. Called once after construction (settings are available).
    /// Idempotent: a second call when already ready no-ops. If the audio
    /// device can't open, `audio_ready` stays false and all methods
    /// no-op - the game runs silent, never crashes. See DESIGN → Audio.
    pub fn init(
        self: *Audio,
        settings: types.Settings,
        diagnostics_sink: ?DiagnosticsSink,
        diagnostics_context: ?*anyopaque,
    ) void {
        if (self.audio_ready) return;
        rl.initAudioDevice();
        if (!rl.isAudioDeviceReady()) return;
        self.audio_ready = true;

        // Load + start the music streams FIRST (looping): the base track,
        // then the intensity layers (probed until the first missing file -
        // see `music_layers`). raylib's stb_vorbis keeps a POINTER to the
        // buffer (no copy), so each layer holds its own bytes in
        // `music_layers[i].data`, freed in `deinit`. Loading music
        // before sfx: LoadSoundFromWave converts to the device format, and
        // the music stream's setup must happen first so the sfx conversion
        // targets the right state.
        var layers: std.ArrayListUnmanaged(MusicLayer) = .empty;
        var layer_index: usize = 0;
        while (layer_index < max_music_layers) : (layer_index += 1) {
            var path_buffer: [path_buffer_size]u8 = undefined;
            const path: []const u8 = if (layer_index == 0)
                "assets/audio/music/ambient"
            else
                std.fmt.bufPrint(
                    &path_buffer,
                    "assets/audio/music/ambient_layer_{d}",
                    .{layer_index},
                ) catch @panic("failed to build music layer path");
            const audio_file = self.file_source.readAudioFile(self.allocator, path) orelse break;
            const stream = rl.loadMusicStreamFromMemory(audio_file.format, audio_file.bytes) catch {
                self.allocator.free(audio_file.bytes);
                break;
            };
            var music = stream;
            music.looping = true;
            // Base on; layers start silent (their volumes are driven by
            // the per-frame active-enemy projection in `updateMusic`).
            layers.append(self.allocator, .{
                .stream = music,
                .data = audio_file.bytes,
                .volume = if (layer_index == 0) 1.0 else 0.0,
            }) catch @panic("failed to append music layer");
            // Phase-lock check: stems must be identical-length loops or the
            // layers drift apart as they loop independently (best-effort
            // report through the caller's diagnostics sink - never let a
            // diagnostics write crash init).
            if (layer_index > 0 and layers.items[0].stream.frameCount != music.frameCount) {
                if (diagnostics_sink) |sink| {
                    var message_buffer: [160]u8 = undefined;
                    if (std.fmt.bufPrint(
                        &message_buffer,
                        "music layer {d} frame count {d} != base {d} (stems must be identical-length loops)\n",
                        .{ layer_index, music.frameCount, layers.items[0].stream.frameCount },
                    )) |message| {
                        sink(diagnostics_context, message);
                    } else |_| {
                        // Best-effort: a format overflow (absurd frame
                        // counts) is skipped, never fatal.
                    }
                }
            }
            rl.playMusicStream(music);
        }
        self.music_layers = layers.toOwnedSlice(self.allocator) catch
            @panic("failed to finalize music layers");

        // Load every sfx AFTER the music stream is set up. A missing/unreadable
        // file caches null (the game continues silent for that sound).
        for (std.meta.tags(types.SoundId)) |sound| {
            self.ensureSoundLoaded(sound);
        }

        self.applyMusicVolumes(settings);
    }

    /// Load a single sfx from the file source into the sound cache. Caches
    /// null on miss/failure (idempotent via cache presence).
    fn ensureSoundLoaded(self: *Audio, sound: types.SoundId) void {
        if (self.sound_cache.contains(sound)) return;
        // The stem is the tag name by construction - every base/one-shot
        // file is named exactly after its enum variant (extension-less;
        // `.wav`/`.ogg` via `FileSource.readAudioFile`).
        var path_buffer: [path_buffer_size]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "assets/audio/sfx/{s}",
            .{@tagName(sound)},
        ) catch @panic("failed to build sfx path");
        const loaded: ?SoundVoices = self.loadSoundVoicesAt(path);
        self.sound_cache.put(self.allocator, sound, loaded) catch
            @panic("failed to cache sound");
    }

    /// Tear down audio: stop + unload the music streams, unload all sfx,
    /// close the audio device. Safe to call when audio was never
    /// initialized (no-op).
    pub fn deinit(self: *Audio) void {
        if (!self.audio_ready) return;
        for (self.music_layers) |*layer| {
            rl.stopMusicStream(layer.stream);
            rl.unloadMusicStream(layer.stream);
            self.allocator.free(layer.data);
        }
        // toOwnedSlice on an empty list yields a zero-length slice -
        // freeing that would be invalid (the freeMissions discipline).
        if (self.music_layers.len > 0) {
            self.allocator.free(self.music_layers);
        }
        self.music_layers = &.{};
        var sounds = self.sound_cache.valueIterator();
        while (sounds.next()) |maybe_voices| {
            if (maybe_voices.*) |voices| self.freeSoundVoices(voices);
        }
        self.sound_cache.deinit(self.allocator);
        // The three layer caches share the SoundVoices value shape, so
        // their teardown is one comptime walk.
        inline for (.{ "skill_layer_cache", "action_layer_cache", "item_layer_cache" }) |cache_name| {
            var cache = @field(self, cache_name).valueIterator();
            while (cache.next()) |voices| self.freeSoundVoices(voices.*);
            @field(self, cache_name).deinit(self.allocator);
        }
        // std's HashMapUnmanaged.deinit ends with `self.* = undefined` -
        // the Debug 0xAA fill makes `metadata` a NON-NULL misaligned pointer
        // (0xAAAAAAAA), so the first `contains` after a deinit->init cycle
        // derefs it + panics with "incorrect alignment" (the import re-boot
        // crash: deinitAudio leaves the caches here, initAudio's first
        // ensureSoundLoaded -> contains trips it). A struct intended for
        // REUSE must be re-initialized to the empty state after deinit.
        self.sound_cache = .empty;
        self.skill_layer_cache = .empty;
        self.action_layer_cache = .empty;
        self.item_layer_cache = .empty;
        rl.closeAudioDevice();
        self.audio_ready = false;
    }

    /// Play the drained sound cues. Each cue plays its base layer and its
    /// specific layer (if any) simultaneously - mix balance is baked into
    /// the asset files, both layers play at the sfx volume. Each play
    /// advances the sound's voice pool round-robin (`playVoices`), so a
    /// re-trigger inside the sample's own duration (held-key undo chains
    /// at the 40ms key repeat) overlaps the previous play instead of
    /// chopping it back to its onset. A missing base or
    /// layer file is SILENT - no fallbacks anywhere, silence is the
    /// "not authored yet" signal (the report tool lists every path). No-op
    /// when audio isn't ready. See DESIGN → Audio (layered cues).
    pub fn playSounds(self: *Audio, sounds: []const types.SoundCue, settings: types.Settings) void {
        if (!self.audio_ready) return;
        const master = @as(f32, @floatFromInt(settings.master_volume)) / 100.0;
        const sfx_vol = @as(f32, @floatFromInt(settings.sound_effects_volume)) / 100.0;
        const volume = sfx_vol * master;
        for (sounds) |cue| {
            if (cue.base) |base| {
                if (self.sound_cache.getPtr(base)) |maybe_voices| {
                    if (maybe_voices.*) |*voices| playVoices(voices, volume);
                }
            }
            if (cue.layer) |layer| switch (layer) {
                .skill => |skill_id| {
                    if (self.getSkillLayer(skill_id)) |voices| playVoices(voices, volume);
                },
                .action => |action| {
                    if (self.getActionLayer(action)) |voices| playVoices(voices, volume);
                },
                .item => |item_action| {
                    if (self.getItemLayer(item_action)) |voices| playVoices(voices, volume);
                },
            };
        }
    }

    /// The loaded voice pool for `skill_id`, or null when no file
    /// exists. Returns the cache-resident pointer (the round-robin index
    /// mutates in place across plays). Lazy, hit-only caching - a miss is
    /// retried on the next cue (so a dropped file works without
    /// relaunching); a hit is cached for the session (decoded audio is
    /// immutable per file path).
    fn getSkillLayer(self: *Audio, skill_id: types.SkillId) ?*SoundVoices {
        if (self.skill_layer_cache.getPtr(skill_id)) |cached| return cached;
        var path_buffer: [path_buffer_size]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "assets/audio/sfx/skills/{s}_layer",
            .{@tagName(skill_id)},
        ) catch @panic("failed to build skill layer path");
        if (self.loadSoundVoicesAt(path)) |voices| {
            self.skill_layer_cache.put(self.allocator, skill_id, voices) catch
                @panic("failed to cache skill layer");
        }
        return self.skill_layer_cache.getPtr(skill_id);
    }

    /// The loaded voice pool for `action`, or null when no file exists.
    /// Same lazy hit-only caching discipline as `getSkillLayer`.
    fn getActionLayer(self: *Audio, action: types.Action) ?*SoundVoices {
        if (self.action_layer_cache.getPtr(action)) |cached| return cached;
        var path_buffer: [path_buffer_size]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "assets/audio/sfx/buttons/{s}_layer",
            .{@tagName(action)},
        ) catch @panic("failed to build action layer path");
        if (self.loadSoundVoicesAt(path)) |voices| {
            self.action_layer_cache.put(self.allocator, action, voices) catch
                @panic("failed to cache action layer");
        }
        return self.action_layer_cache.getPtr(action);
    }

    /// The loaded voice pool for the item action `item_action`, or null
    /// when no file exists. Same lazy hit-only caching discipline as
    /// `getSkillLayer`.
    fn getItemLayer(self: *Audio, item_action: types.ItemActionSound) ?*SoundVoices {
        if (self.item_layer_cache.getPtr(item_action)) |cached| return cached;
        var path_buffer: [path_buffer_size]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "assets/audio/sfx/items/{s}_layer",
            .{@tagName(item_action)},
        ) catch @panic("failed to build item layer path");
        if (self.loadSoundVoicesAt(path)) |voices| {
            self.item_layer_cache.put(self.allocator, item_action, voices) catch
                @panic("failed to cache item layer");
        }
        return self.item_layer_cache.getPtr(item_action);
    }

    /// Load a sound's voice pool from `path_without_extension` (the
    /// FileSource audio candidate policy applies - `.wav` then `.ogg`).
    /// Returns null on any miss/decode failure; the caller decides
    /// caching. Alias creation degrades gracefully: a failed alias yields
    /// a smaller pool (the owning sound alone still plays, with raylib's
    /// restart-on-retrigger semantics).
    fn loadSoundVoicesAt(self: *Audio, path_without_extension: []const u8) ?SoundVoices {
        const audio_file = self.file_source.readAudioFile(self.allocator, path_without_extension) orelse
            return null;
        defer self.allocator.free(audio_file.bytes);
        const wave = rl.loadWaveFromMemory(audio_file.format, audio_file.bytes) catch return null;
        defer rl.unloadWave(wave);
        const owner = rl.loadSoundFromWave(wave);
        if (!rl.isSoundValid(owner)) return null;

        var buffer: [max_sound_voices]rl.Sound = undefined;
        buffer[0] = owner;
        var voice_count: usize = 1;
        const wanted_count = voiceCountFor(owner);
        while (voice_count < wanted_count) : (voice_count += 1) {
            const alias = rl.loadSoundAlias(owner);
            if (!rl.isSoundValid(alias)) break;
            buffer[voice_count] = alias;
        }
        const voices = self.allocator.dupe(rl.Sound, buffer[0..voice_count]) catch
            @panic("failed to allocate sound voices");
        return .{ .voices = voices, .next = 0 };
    }

    /// Unload a voice pool: aliases first (their buffers point into the
    /// owner's sample data - unloading the owner first would leave them
    /// dangling), then the owning sound, then the slice.
    fn freeSoundVoices(self: *Audio, voices: SoundVoices) void {
        for (voices.voices[1..]) |alias| rl.unloadSoundAlias(alias);
        rl.unloadSound(voices.voices[0]);
        self.allocator.free(voices.voices);
    }

    /// Advance every music stream each frame (raylib requires it for
    /// streaming) + drive the intensity layers: each layer's volume lerps
    /// toward its target - the base always 1.0, layer i on when
    /// `active_enemy_count >= i` - then the music/master settings scaling
    /// is applied. `active_enemy_count` is the frame's projection of ALIVE,
    /// AGGRO'D, enemy-team entities: a state projection, not an event, so
    /// it is replay/undo-safe by construction (see DESIGN → Audio -
    /// layered music). No-op when audio isn't ready.
    pub fn updateMusic(
        self: *Audio,
        active_enemy_count: u32,
        delta_microseconds: u64,
        settings: types.Settings,
    ) void {
        if (!self.audio_ready) return;
        const fade_fraction = @min(
            @as(f32, 1.0),
            @as(f32, @floatFromInt(delta_microseconds)) /
                @as(f32, @floatFromInt(music_fade_microseconds)),
        );
        for (self.music_layers, 0..) |*layer, layer_index| {
            rl.updateMusicStream(layer.stream);
            const target: f32 = if (layer_index == 0)
                1.0
            else if (active_enemy_count >= layer_index)
                musicLayerVolume(layer_index)
            else
                0.0;
            layer.volume += (target - layer.volume) * fade_fraction;
        }
        self.applyMusicVolumes(settings);
    }

    /// Apply the music/master settings scaling to every layer's current
    /// tier volume (the settings half of a layer's final volume - the
    /// tier half is `layer.volume`). Called per frame from `updateMusic`
    /// and once at init so the first stream never blares at raylib's
    /// default volume. No-op when audio isn't ready.
    fn applyMusicVolumes(self: *Audio, settings: types.Settings) void {
        if (!self.audio_ready) return;
        const master = @as(f32, @floatFromInt(settings.master_volume)) / 100.0;
        const music_vol = @as(f32, @floatFromInt(settings.music_volume)) / 100.0;
        for (self.music_layers) |*layer| {
            rl.setMusicVolume(layer.stream, layer.volume * music_vol * master);
        }
    }
};
