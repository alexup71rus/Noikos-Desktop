#!/usr/bin/env python3
import argparse
import hashlib
import io
import json
import os
import re
import shutil
import sys
import threading
import time
import unicodedata
import wave
from pathlib import Path


MODEL_SHA256 = "7ba04d42340fe0398042eed2e0d12d62e23096d626b1b9feff4dcb1309197ab4"
MODEL_SIZE = 145382211
SPEAKERS = ("xenia", "kseniya", "baya", "aidar", "eugene")
SAMPLE_RATE = 24000
MAX_TEXT_BYTES = 64 * 1024
CHUNK_LENGTH = 280
UUID = re.compile(r"[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}")

# Russian pronunciations of common names and abbreviations. Other English words
# use the local CMU pronunciation dictionary with a letter-by-letter fallback.
TECH_WORDS = {
    "ai": "эй ай", "api": "эй пи ай", "asr": "эй эс ар", "chatgpt": "чат джи пи ти",
    "claude": "клод", "cpu": "си пи ю", "css": "си эс эс", "docker": "докер",
    "github": "гитхаб", "gpt": "джи пи ти", "gpu": "джи пи ю", "html": "эйч ти эм эл",
    "https": "эйч ти ти пи эс", "http": "эйч ти ти пи", "ios": "ай о эс", "json": "дж+ейсон",
    "llm": "эл эл эм", "macos": "мак о эс", "mcp": "эм си пи", "mlx": "эм эл экс",
    "openai": "оупен эй ай", "piper": "пайпер", "python": "пайтон", "qwen": "квен",
    "ram": "рэм", "silero": "сил+еро", "supergem": "с+уперджем", "swift": "свифт",
    "tts": "ти ти эс", "ui": "ю ай", "url": "ю ар эл", "usb": "ю эс би", "vpn": "ви пи эн",
}
LETTER_NAMES = dict(zip("abcdefghijklmnopqrstuvwxyz", (
    "эй", "би", "си", "ди", "и", "эф", "джи", "эйч", "ай", "джей", "кей", "эл", "эм",
    "эн", "оу", "пи", "кью", "ар", "эс", "ти", "ю", "ви", "дабл ю", "экс", "уай", "зи",
)))
PHONEMES = {
    "AA": "а", "AE": "э", "AH": "а", "AO": "о", "AW": "ау", "AY": "ай", "EH": "э",
    "ER": "эр", "EY": "эй", "IH": "и", "IY": "и", "OW": "оу", "OY": "ой",
    "UH": "у", "UW": "у", "B": "б", "CH": "ч", "D": "д", "DH": "з", "F": "ф",
    "G": "г", "HH": "х", "JH": "дж", "K": "к", "L": "л", "M": "м", "N": "н",
    "NG": "нг", "P": "п", "R": "р", "S": "с", "SH": "ш", "T": "т", "TH": "с",
    "V": "в", "W": "у", "Y": "й", "Z": "з", "ZH": "ж",
}
LATIN_WORD = re.compile(r"[A-Za-zÀ-ÖØ-öø-ÿĀ-ž]+(?:'[A-Za-zÀ-ÖØ-öø-ÿĀ-ž]+)*")
CAMEL_PART = re.compile(r"[A-Z]+(?=[A-Z][a-z]|$)|[A-Z]?[a-z]+|[A-Z]")
DIGIT_TEXT = "ноль один два три четыре пять шесть семь восемь девять".split()
TEENS = "десять одиннадцать двенадцать тринадцать четырнадцать пятнадцать шестнадцать семнадцать восемнадцать девятнадцать".split()
TENS = "двадцать тридцать сорок пятьдесят шестьдесят семьдесят восемьдесят девяносто".split()
HUNDREDS = "сто двести триста четыреста пятьсот шестьсот семьсот восемьсот девятьсот".split()
SCALES = (
    ("тысяча", "тысячи", "тысяч"),
    ("миллион", "миллиона", "миллионов"),
    ("миллиард", "миллиарда", "миллиардов"),
    ("триллион", "триллиона", "триллионов"),
)
NUMBER = re.compile(
    r"(?<!\d)([−-]?)(?:([₽$€])\s*)?(\d+(?:[ \u00a0\u202f]\d{3}(?!\d))*)"
    r"(?:([.,])(\d+)(?!\d))?(?:\s*([%₽$€]))?"
)
DECIMAL_UNITS = ("десят", "сот", "тысячн", "десятитысячн", "стотысячн", "миллионн")
INFLECTED_UNITS = {
    "%": ("процент", "процента", "процентов"),
    "₽": ("рубль", "рубля", "рублей"),
    "$": ("доллар", "доллара", "долларов"),
    "€": ("евро", "евро", "евро"),
}


def english_word(word, pronunciations):
    word = word.translate(str.maketrans({"ß": "ss", "æ": "ae", "œ": "oe", "ø": "o",
                                        "Æ": "AE", "Œ": "OE", "Ø": "O"}))
    word = unicodedata.normalize("NFKD", word).encode("ascii", errors="ignore").decode("ascii")
    key = word.lower()
    if key in TECH_WORDS:
        return TECH_WORDS[key]
    if word.isupper() and len(word) <= 5:
        return " ".join(LETTER_NAMES[letter] for letter in key if letter in LETTER_NAMES)
    phones = pronunciations.get(key.encode("ascii"))
    if phones:
        return "".join(
            ("+" if phone.endswith("1") else "") + PHONEMES[phone.rstrip("012").upper()]
            for phone in phones.decode("ascii").split()
        )
    parts = CAMEL_PART.findall(word)
    if len(parts) > 1:
        return " ".join(english_word(part, pronunciations) for part in parts)
    return " ".join(LETTER_NAMES[letter] for letter in key if letter in LETTER_NAMES)


def plural_form(last_two):
    last = last_two % 10
    if last == 1 and last_two != 11:
        return 0
    if 2 <= last <= 4 and not 12 <= last_two <= 14:
        return 1
    return 2


def cardinal(number, feminine=False):
    if number == 0:
        return DIGIT_TEXT[0]
    groups = []
    scale = 0
    while number:
        number, group = divmod(number, 1000)
        if group:
            hundred, last_two = divmod(group, 100)
            ten, unit = divmod(last_two, 10)
            words = [HUNDREDS[hundred - 1]] if hundred else []
            if ten == 1:
                words.append(TEENS[unit])
            else:
                if ten:
                    words.append(TENS[ten - 2])
                if unit:
                    feminine_group = scale == 1 or scale == 0 and feminine
                    words.append(("одна", "две")[unit - 1] if feminine_group and unit < 3 else DIGIT_TEXT[unit])
            if scale:
                words.append(SCALES[scale - 1][plural_form(last_two)])
            groups.append(" ".join(words))
        scale += 1
    return " ".join(reversed(groups))


def spell_number(match):
    sign, prefix_unit, integral, separator, fraction, suffix_unit = match.groups()
    unit = suffix_unit or prefix_unit
    integral = "".join(str(unicodedata.decimal(digit)) for digit in integral if digit.isdecimal())
    final_group = int(integral[-2:])
    decimal = fraction is not None and len(fraction) <= len(DECIMAL_UNITS)
    if len(integral) > 15 or integral.startswith("0") and len(integral) > 1:
        words = " ".join(DIGIT_TEXT[int(digit)] for digit in integral)
    else:
        words = cardinal(int(integral), feminine=decimal)
    if decimal:
        whole = "целая" if plural_form(final_group) == 0 else "целых"
        denominator = DECIMAL_UNITS[len(fraction) - 1]
        denominator += "ая" if plural_form(int(fraction[-2:])) == 0 else "ых"
        words += f" {whole} {cardinal(int(fraction), feminine=True)} {denominator}"
    elif fraction:
        divider = "запятая" if separator == "," else "точка"
        words += " " + divider + " " + " ".join(DIGIT_TEXT[unicodedata.decimal(digit)] for digit in fraction)
    if unit:
        ending = 1 if fraction else plural_form(final_group)
        words += " " + INFLECTED_UNITS[unit][ending]
    return (" минус " if sign else " ") + words + " "


def normalize(text, pronunciations):
    text = unicodedata.normalize("NFC", text).strip()
    text = re.sub(r"\[([^\[\]\n]+)\]\([^\n)]*\)", r"\1", text)
    text = re.sub(r"^[ \t]*(?:[-*+]\s+|\d+[.)][ \t]+)", "", text, flags=re.MULTILINE)
    text = re.sub(r"([А-Яа-яЁё])\u0301", r"+\1", text)
    text = text.translate(str.maketrans({"—": ", ", "–": ", ", "…": "...", "’": "'", "`": ""}))
    # Separate dotted versions and time components before decimal normalization.
    text = re.sub(r"\d+(?:\.\d+){2,}", lambda match: match[0].replace(".", " точка "), text)
    text = re.sub(r"(?<=\d):(?=\d)", " двоеточие ", text)
    text = re.sub(r"(?<=\d)[-−](?=\d)", " до ", text)
    text = re.sub(r"(?<=[A-Za-zА-Яа-яЁё])[-−](?=\d)", " ", text)
    text = NUMBER.sub(spell_number, text)
    text = LATIN_WORD.sub(lambda match: " " + english_word(match[0], pronunciations) + " ", text)
    text = re.sub(r"(?<=\w)\+(?=\s+\w)|\+(?![АЕЁИОУЫЭЮЯаеёиоуыэюя])", " плюс ", text)
    text = re.sub(r"[^А-Яа-яЁё\s.,!?:;\-+]", " ", text)
    text = re.sub(r"\s+([.,!?:;])", r"\1", text)
    return " ".join(text.split())


def text_chunks(text):
    # Preserve sentence context for automatic accents and keep model inputs bounded.
    while len(text) > CHUNK_LENGTH:
        prefix = text[:CHUNK_LENGTH + 1]
        breaks = [match.end() for match in re.finditer(r"[.!?;]\s", prefix)]
        if breaks and breaks[-1] >= CHUNK_LENGTH // 3:
            split = breaks[-1]
        else:
            split = prefix.rfind(" ")
            if split <= 0:
                split = CHUNK_LENGTH
        yield text[:split].strip()
        text = text[split:].strip()
    if text:
        yield text


def load_pronunciations():
    import cmudict

    # Silero uses only the primary pronunciation. Keep the CMU phone sequence
    # as bytes and parse it when its word is spoken.
    with cmudict.dict_stream() as dictionary:
        pronunciations = {}
        for line in dictionary:
            word, _, phones = line.partition(b" ")
            if not word.endswith(b")"):
                pronunciations[word] = phones.partition(b" #")[0].strip()
    return pronunciations


class ModelIntegrityError(Exception):
    pass


class Synthesizer:
    def __init__(self, path):
        # Import the exact bytes that passed validation, even if the file is replaced.
        with path.open("rb") as file:
            weights = file.read(MODEL_SIZE + 1)
        if hashlib.sha256(weights).hexdigest() != MODEL_SHA256:
            raise ModelIntegrityError

        import torch

        self.torch = torch
        self.pronunciations = None
        torch.set_num_threads(4)
        torch.set_num_interop_threads(1)
        self.model = torch.package.PackageImporter(io.BytesIO(weights)).load_pickle("tts_models", "model")
        self.model.to(torch.device("cpu"))
        if not set(SPEAKERS).issubset(self.model.speakers):
            raise ModelIntegrityError
        self.render("Привет. Р+ада тебя в+идеть.", SPEAKERS[0])

    def render(self, text, speaker):
        with self.torch.inference_mode():
            audio = self.model.apply_tts(
                text=text, speaker=speaker, sample_rate=SAMPLE_RATE, put_accent=True,
                put_yo=True, put_stress_homo=True, put_yo_homo=True,
            )
        return (audio.detach().cpu().numpy().clip(-1.0, 1.0) * 32767).astype("<i2").tobytes()

    def write(self, text, speaker, output):
        if self.pronunciations is None and LATIN_WORD.search(text):
            # Some conversations never use Latin script. Keep the dictionary
            # off the critical path of warming up the Russian voice.
            self.pronunciations = load_pronunciations()
        text = normalize(text, self.pronunciations or {})
        if not re.search(r"[А-Яа-яЁё]", text):
            raise ValueError("empty speech input")
        with wave.open(str(output), "wb") as audio:
            audio.setnchannels(1)
            audio.setsampwidth(2)
            audio.setframerate(SAMPLE_RATE)
            for chunk in text_chunks(text):
                if re.search(r"[А-Яа-яЁё]", chunk):
                    if chunk[-1] not in ".!?;":
                        chunk += "."
                    audio.writeframesraw(self.render(chunk, speaker))


def remove_orphan_workspace(workspace):
    # The app creates a private directory and launches the worker inside it.
    prefix = "supergem-silero-"
    if workspace.name.startswith(prefix) and UUID.fullmatch(workspace.name.removeprefix(prefix)):
        try:
            if workspace.is_absolute() and workspace.resolve() == Path.cwd() and not workspace.is_symlink():
                shutil.rmtree(workspace, ignore_errors=True)
        except OSError:
            pass


def watch_parent(parent, workspace):
    while os.getppid() == parent:
        time.sleep(0.5)
    remove_orphan_workspace(workspace)
    os._exit(1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--workspace", type=Path)
    parser.add_argument("--parent", type=int)
    args = parser.parse_args()
    if not args.check:
        if args.workspace is None or args.parent is None:
            parser.error("--workspace and --parent are required")
        threading.Thread(target=watch_parent, args=(args.parent, args.workspace), daemon=True).start()

    try:
        return run_worker(args)
    finally:
        if not args.check and os.getppid() != args.parent:
            remove_orphan_workspace(args.workspace)


def run_worker(args):
    protocol = sys.stdout
    sys.stdout = sys.stderr
    try:
        engine = Synthesizer(args.model)
    except ModelIntegrityError:
        print("invalid-model", file=protocol, flush=True)
        return 2
    except Exception:
        if args.check:
            raise
        print("startup-failed", file=protocol, flush=True)
        return 1
    if args.check:
        return 0

    print("ready", file=protocol, flush=True)
    for line in sys.stdin.buffer:
        try:
            request = json.loads(line)
            token, speaker = request["id"], request["speaker"]
            if not UUID.fullmatch(token) or speaker not in SPEAKERS:
                return 1
        except (TypeError, KeyError, ValueError):
            return 1
        try:
            payload = (args.workspace / f"{token}.txt").read_bytes()
            if not payload or len(payload) > MAX_TEXT_BYTES:
                raise ValueError("invalid speech input length")
            engine.write(payload.decode("utf-8"), speaker, args.workspace / f"{token}.wav")
        except Exception:
            print(f"error {token}", file=protocol, flush=True)
        else:
            print(f"ok {token}", file=protocol, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
