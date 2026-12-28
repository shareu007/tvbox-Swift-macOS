"""Exercise the app's VLC timing policy against a deliberately slow video sink.

Each synthetic frame encodes its index as sixteen black/white stripes. Reading
the displayed pixels lets us compare actual video presentation with libVLC's
audio master clock, rather than merely checking that playback time advances.
"""

import argparse
import ctypes
import json
from pathlib import Path
import statistics
import subprocess
import time


WIDTH, HEIGHT, FPS = 160, 90, 30


def make_fixture(path, ffmpeg):
    process = subprocess.Popen([
        ffmpeg, "-hide_banner", "-loglevel", "error", "-f", "rawvideo",
        "-pixel_format", "rgb24", "-video_size", f"{WIDTH}x{HEIGHT}",
        "-framerate", str(FPS), "-i", "pipe:0", "-f", "lavfi",
        "-i", "anullsrc=r=48000:cl=stereo", "-t", "30", "-c:v", "libx264",
        "-preset", "ultrafast", "-qp", "0", "-pix_fmt", "yuv420p",
        "-c:a", "aac", str(path)
    ], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    try:
        for frame in range(30 * FPS):
            row = b"".join(bytes([255 if frame & (1 << bit) else 0]) * 30 for bit in range(16))
            process.stdin.write(row * HEIGHT)
        process.stdin.close()
        if process.wait(timeout=10) != 0:
            raise RuntimeError("Unable to generate the synthetic A/V fixture")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def probe(library, fixture, configuration):
    lib = ctypes.CDLL(str(library))
    pointer, char_pointer = ctypes.c_void_p, ctypes.c_char_p
    integer, unsigned = ctypes.c_int, ctypes.c_uint

    def function(name, result, arguments):
        value = getattr(lib, name)
        value.restype, value.argtypes = result, arguments
        return value

    create = function("libvlc_new", pointer, [integer, ctypes.POINTER(char_pointer)])
    create_media = function("libvlc_media_new_path", pointer, [pointer, char_pointer])
    add_option = function("libvlc_media_add_option", None, [pointer, char_pointer])
    create_player = function("libvlc_media_player_new_from_media", pointer, [pointer])
    get_time = function("libvlc_media_player_get_time", ctypes.c_int64, [pointer])
    get_audio_track = function("libvlc_audio_get_track", integer, [pointer])
    play = function("libvlc_media_player_play", integer, [pointer])
    stop = function("libvlc_media_player_stop", None, [pointer])
    release_player = function("libvlc_media_player_release", None, [pointer])
    release_media = function("libvlc_media_release", None, [pointer])
    release_library = function("libvlc_release", None, [pointer])
    lock_type = ctypes.CFUNCTYPE(pointer, pointer, ctypes.POINTER(pointer))
    display_type = ctypes.CFUNCTYPE(None, pointer, pointer)
    set_callbacks = function("libvlc_video_set_callbacks", None,
                             [pointer, lock_type, pointer, display_type, pointer])
    set_format = function("libvlc_video_set_format", None,
                          [pointer, char_pointer, unsigned, unsigned, unsigned])

    # Keep decode cost small and deterministic; only the output is overloaded.
    options = ["--quiet", "--no-video-title-show", "--avcodec-hw=none"] + configuration["instance"]
    arguments = (char_pointer * len(options))(*(value.encode() for value in options))
    instance = create(len(options), arguments)
    if not instance:
        raise RuntimeError("Unable to initialize VLC")
    media = create_media(instance, str(fixture).encode())
    if not media:
        release_library(instance)
        raise RuntimeError("Unable to open the synthetic media")
    for option in configuration["media"]:
        add_option(media, f":{option}".encode())
    player = create_player(media)
    if not player:
        release_media(media)
        release_library(instance)
        raise RuntimeError("Unable to initialize the VLC player")
    pixels = ctypes.create_string_buffer(WIDTH * HEIGHT * 4)
    last_frame = [None]
    observations = []

    @lock_type
    def lock(_opaque, planes):
        planes[0] = ctypes.addressof(pixels)
        return None

    @display_type
    def display(_opaque, _picture):
        frame = sum(1 << bit for bit in range(16)
                    if pixels[(HEIGHT // 2 * WIDTH + bit * 10 + 5) * 4][0] > 128)
        last_frame[0] = frame / FPS
        # 65 ms exceeds the 33 ms frame budget. Late frames must be discarded
        # instead of accumulating behind the audio clock.
        time.sleep(0.065)

    try:
        set_callbacks(player, lock, None, display, None)
        set_format(player, b"RV32", WIDTH, HEIGHT, WIDTH * 4)
        if play(player) != 0:
            raise RuntimeError("Unable to start VLC playback")
        deadline = time.monotonic() + 18
        while time.monotonic() < deadline and get_time(player) < 11000:
            time.sleep(0.1)
            audio_time = get_time(player) / 1000
            if audio_time > 8 and last_frame[0] is not None:
                observations.append(audio_time - last_frame[0])
        if get_audio_track(player) < 0 or len(observations) < 15:
            raise RuntimeError("The probe needs active audio and rendered video")
    finally:
        stop(player)
        release_player(player)
        release_media(media)
        release_library(instance)

    lag = statistics.median(observations)
    print(json.dumps({"samples": len(observations), "median_video_lag_seconds": lag}), flush=True)
    # libVLC reports input time in coarse steps; a median avoids mistaking that
    # quantization for drift. The old policy builds up more than one second.
    return 0 if abs(lag) < 0.4 else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", type=Path, required=True)
    parser.add_argument("--fixture", type=Path, required=True)
    parser.add_argument("--ffmpeg", required=True)
    parser.add_argument("--configuration", required=True)
    args = parser.parse_args()
    make_fixture(args.fixture, args.ffmpeg)
    return probe(args.library, args.fixture, json.loads(args.configuration))


if __name__ == "__main__":
    raise SystemExit(main())
