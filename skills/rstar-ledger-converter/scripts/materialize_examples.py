#!/usr/bin/env python3
# Materialize the synthetic binary examples for the Rstar ledger-converter skill.
# The repository and SkillHub packages ship only UTF-8 text; nine synthetic
# binary fixtures (XLSX/ZIP/images) are embedded below as exact base64 so the
# frozen docs/import tutorials keep working after extracting a package. Every
# decoded file is verified against its original SHA-256 and byte size.
# Python 3.8+ standard library only; no network, no subprocess, no floats.
#
# --out DIR is the examples root (it receives sample-ledger.csv etc. directly),
# not the Skill root. When DIR resolves to the Skill's own examples/ directory,
# text copies are a no-op and only the nine binary files are decoded; when DIR
# is another directory, text examples are copied alongside the decoded files.

import argparse
import base64
import hashlib
import os
import sys

sys.dont_write_bytecode = True

USAGE = "usage: materialize_examples.py --out <examples-dir>\n"


class MaterializeError(Exception):
    pass


# Relative to the examples root; sha256, size and base64 of each original file.
BINARY_EXAMPLES = {
    "legacy-fixtures/rstar-legacy-6sheet.xlsx": (
        "ea9a80b500e573cbfc93a6f0ebb49c9fd2c31e454b0fca228a1112c9aa52b053",
        4877,
        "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",
    ),
    "legacy-fixtures/rstar-legacy-6sheet-refund.xlsx": (
        "8db5242510b0112b2991d2d4336388036eac36d95189247b47c81ff22e8537d7",
        4343,
        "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"
        "8Fcpud/SVRgy2orO8636AKGLrrimIwke7najDg+gOE94YrKpF6KIMnWCvsyarW9hnDIUopC79mvzy/eRP7EHloKC"
        "sYAp80PigFTSBAYmXpjzyZwDZqZHE/3AYByRHCqEBDtgGTMw4NqLIZ1neYy5IdcT5oA858UMhMzL4wCxZFjERH6Z"
        "DWmAuHylc5AVKUa57qKgAC3TTMMA+QS4drc2jDhybRouGlT2Iave58NgChjcAT4p+ARPcSrrPnPt7rYZVkSebEm6"
        "DNMFDFxxUBcn5zbkrg0/f4PeNzOkxcRrO/HFqYLJajGt51K7eRWVV9v3rwpsWA9rbv6HjWhhncdLUX5SMKNaTHT3"
        "IvZf/sTG9LDamni4VjDjehFYr8eVkoKZ0Dy7rc5tVVQaonKnwCb1eqo0Wq+Hvxkok96Lu9WLu6XjWqaVTpj9iVTa"
        "SFkZ01QFXwvsM5NKJaulRCty3H05dLRSV+VeC/s6z+j4TNy8qXKvhbVrzdbbRrzb6FQ3o62qKrN6k26XRXk7LpVk"
        "c6330/bekeqQ4Y/7DfYuTvcDUEsDBBQAAAAIAAAAIVCgUNGzRQEAAJYDAAAYAAAAeGwvd29ya3NoZWV0cy9zaGVl"
        "dDMueG1sldNNSgMxFADgqwzZ27QuREomRa31Z6seIExjZ3AmGZLQ6q4rW0QXwqAulKJYdWURpdr2Om3a3sK0iCiM"
        "QjYhecn78iAvqHAYhU6VChlw5oJcJgscyjxeDljFBXu7pYVl4EhFWJmEnFEXHFEJChjVuDiQPqXKMflMusBXKs5D"
        "KD2fRkRmeEyZ2dnnIiLKLEUFylhQUp4nRSFczGaXYEQCBjCax4pEEYwErznC1GGi3myykgOOckHAwoDRHSVMPJAY"
        "za/Ny5h4piTjSiqqFGB92dbXLQQVRnB2DHpfzKoVM22cT+9uUpg1K2b4UR/3H0fN4/HLIAUr2mH90/+wdSts8vag"
        "m+8pTMmKGXV6+qL3J7Zhh9039OtTCrNp1wIn7WlST2G2LN/ubPJ8q5OuTjop2LZdTUl3OLj6zUDT6Wb80frw+0/h"
        "T1BLAwQUAAAACAAAACFQoFDRs0UBAACWAwAAGAAAAHhsL3dvcmtzaGVldHMvc2hlZXQ0LnhtbJXTTUoDMRQA4KsM"
        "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",
    ),
    "sample-ledger.xlsx": (
        "80277a06e4ddbca8925f47e6f1fcf1c9cfa748a3fba31844b78ae3157c5e7e3d",
        2582,
        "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"
        "AAC7CAAAAAA=",
    ),
    "sample-ledger-v2.xlsx": (
        "fa9c1e2a3f842b4c7b31db2b88215367e233f14683ec343954bffb65387e042c",
        3122,
        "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"
        "BQYAAAAABQAFAEUBAADXCgAAAAA=",
    ),
    "photo-package-sample.zip": (
        "17ec81a2a1bd8af3f9524f4e1dcef2d55e124addd8b5929daa52f57db1c11ae4",
        1887,
        "UEsDBBQAAAAIAAAAIVB7YImoQAIAAIUEAAAKAAAAbGVkZ2VyLmNzdnWTzW7aQBDH7zwF8nmC1gYC4dqceogqVa2U"
        "N+kRRF0oBExbviRoKCmUKCF8JBQSSOBlPLv2qa/QsdcuUMCX9c7uzm//M//9s1iJ8QIv88BrXd5sAXZ6FAAcGc5g"
        "Z77YV9/Bmvzi2Rng8IlXn7wJz3XtchLMx4I1aPPylJeH3sS++igGNaCYuaiL3JQnU4DJljWZyQTEyPCHa8DHlOgV"
        "wHyu8/QP4J/zYnFnTWi52KIlD83HGVHMfFAZYwFCYGYOGtOOj1j8SI0GVZYIswRjYHdKdncA+LWKlTbE1JAWBtGZ"
        "m8u8/W1qtS+w0Ab5Kfz3DDtVbyeWsjxbUuDd21NaU1mIcsVULbyPpSXUKOF8Fr/7SX8QUUNhzWOZq7YoX2+yal3U"
        "07i6FXovIPp9c37hXMbVr8DrN+culJgRdR8xTtJ21WmhOPOAojiiOvk0a5rDQk00lnZjaleamDYUBZ8raMwURYH3"
        "Z6cejcFuLY+D7GRXXDTuFGRHHC51r/3A60PKKssoY3TO6eKrs3O6qcMKRRlAAOdlsgPvL/9jSoU41s0XA3h2JXot"
        "CNMd1+DtDvLmDeUhtajf8maWzGYNRvKc4kJBwhxLbsJiGzCdnFmlDah3PR9j49LZrWoHuTi7d7lS6hrgI710G7x/"
        "7TvM0w7oJJhfYKexWPyExr1MIONrqdZLn17kmhsPsrj3KACi+/Nvm0e20BdmVCkus7vto2K6b3dNOAmqkYQmlSVb"
        "jou2dWyaUkasVFk8LMz53IfIY76Ev1BLAwQUAAAACAAAACFQ8eBIMfsAAACrAQAACgAAAHBob3Rvcy5jc3at0D1K"
        "Q1EQhuH+ruWazJkzM2dOaWfvCs7PHH8Kc4kBNyCIoKSyssoG1C6QIru5Me7CFCIELC2/5uHj3b187J7f9quncbnu"
        "x9ft5+PD12ozbpY/Y79+H7f3/fnZKbJ0rnf9cDlbzG6nAOCmcyt2NSxO3GS4ueizay0WteRTUMipQsyepBD6ihWM"
        "RB1HFA0xOzUlVyOqD5IiiRAcePyTx8n1cOBra2AQiRogaNDcCoZgHENIJomjEqI6zKIlmwRBKFJN2YiBuMOj9/jL"
        "+8md5aEvEUprwlGIk3eYUBUoCjdfc/EE4rzXFtBTa1yl1oyFg0VL1Yrjjo58+u8631BLAwQUAAAAAAAAACFQUQ/a"
        "AkUAAABFAAAAGQAAAHBob3Rvcy8wMDAxL3JlY2VpcHQtMS5wbmeJUE5HDQoaCgAAAA1JSERSAAAAAQAAAAEIAgAA"
        "AJB3U94AAAAMSURBVHicY/jPwAAAAwEBAMn+ku8AAAAASUVORK5CYIJQSwMEFAAAAAAAAAAhUCCa202gAAAAoAAA"
        "ABkAAABwaG90b3MvMDAwMS9yZWNlaXB0LTIuanBn/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJ"
        "CQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA"
        "/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2VBLAwQUAAAA"
        "AAAAACFQLWIRfioAAAAqAAAAGgAAAHBob3Rvcy8wMDAyL3JlY2VpcHQtMy53ZWJwUklGRiIAAABXRUJQVlA4IBYA"
        "AAAwAQCdASoBAAEADsD+JaQAA3AAAAAAUEsDBBQAAAAAAAAAIVBRD9oCRQAAAEUAAAAZAAAAcGhvdG9zLzAwMDQv"
        "cmVjZWlwdC0xLnBuZ4lQTkcNChoKAAAADUlIRFIAAAABAAAAAQgCAAAAkHdT3gAAAAxJREFUeJxj+M/AAAADAQEA"
        "yf6S7wAAAABJRU5ErkJgglBLAQIUAxQAAAAIAAAAIVB7YImoQAIAAIUEAAAKAAAAAAAAAAAAAACkgQAAAABsZWRn"
        "ZXIuY3N2UEsBAhQDFAAAAAgAAAAhUPHgSDH7AAAAqwEAAAoAAAAAAAAAAAAAAKSBaAIAAHBob3Rvcy5jc3ZQSwEC"
        "FAMUAAAAAAAAACFQUQ/aAkUAAABFAAAAGQAAAAAAAAAAAAAApIGLAwAAcGhvdG9zLzAwMDEvcmVjZWlwdC0xLnBu"
        "Z1BLAQIUAxQAAAAAAAAAIVAgmttNoAAAAKAAAAAZAAAAAAAAAAAAAACkgQcEAABwaG90b3MvMDAwMS9yZWNlaXB0"
        "LTIuanBnUEsBAhQDFAAAAAAAAAAhUC1iEX4qAAAAKgAAABoAAAAAAAAAAAAAAKSB3gQAAHBob3Rvcy8wMDAyL3Jl"
        "Y2VpcHQtMy53ZWJwUEsBAhQDFAAAAAAAAAAhUFEP2gJFAAAARQAAABkAAAAAAAAAAAAAAKSBQAUAAHBob3Rvcy8w"
        "MDA0L3JlY2VpcHQtMS5wbmdQSwUGAAAAAAYABgCNAQAAvAUAAAAA",
    ),
    "photo-package-export-sample.zip": (
        "33655e08343326787e69eabf067a9b2c25e97e8942edb51d1a3704081a58b9b8",
        2606,
        "UEsDBBQAAAAIAAAAIVDiR8VNQgIAAIsEAAAKAAAAbGVkZ2VyLmNzdnWTS2/aQBDH70j5DsjnCVobCIRrc+ohqlS1"
        "Ur5JjyDqQiE82pqHBA0lhRI1hEdCITEJfBnPrn3qV+gYL68Cvtie3Znf/mf++3c6F8MpXmWBV9q83gBsdSgAOCi4"
        "Lyf1xbn+DvboF09PAPtPvPwkf3im7RhxsB5zdq/JjTE3+vLHuf4oehWgmDWtisyYxxOA8YY9mngFiJHiDzeAjwnR"
        "yYH1XOXJH8A/Z8X0zh7Rcr5BSxLNhymRT31QGWNHPmJgygSNaSfHLHqshv0qiwVZjDFwWkWn3QP8WsZSEyJqQAuC"
        "aJnWLOt8G9vNS8w1wXsU/meCrbLcicU0TxcVePf2jNZUFqBaEVUL7oVpMTVMvCWM3/2kLwipgaAmYda8KYybTVil"
        "jXoS57dC7/hEt2uZl+5pFh1Q4PWbiwWVoCF1LzJK4nb1aYEok0SRH1Crljh7nMFcRdRmTm3slOqYLCgKPpewMFEU"
        "Bd6fn0kcgz3tPPGz01154ajbkx15ONOlBYBX+1TW66QXozx3kq/OL+ioLiwQZgBHPjQN8gTvzv6DehpxqFsvBeDp"
        "ueg0IEinXJO3p8jrv6kOMfVbXk+T4ezeQKa5TJAs15abrMgGSyd3lmkD6m3pZaxdubtV7SAWJ/cediF1DVgxZb0N"
        "4GqAh4HaAZ1EW3bYZec/YeHey5fhFdZ+6dKtXGOjfhaV9wIgvL/8tnu8ES6FFcoU98ovxud2c3GB14hTvxqKaZ6y"
        "eMO10baOTVt6ETthiIepZZpLipe2EvEPUEsDBBQAAAAIAAAAIVBEy8k3/gAAAIcCAAAKAAAAcGhvdG9zLmNzds2R"
        "PU4DQQxG+5xltfF4PB67pKPnANH8eEAUZAVIXAAJIYFSUVHlAkAXKUVusyHcghQU6beh/Jqnp/ft3772rx+H9cu4"
        "2nTj++77+elnvR23q79x2HyOu8fu4vwMA89c57rhanm/vJvfurlbZNeaFrHkUxTIqYJmT1wIfcUKRiwuKLJEzU5M"
        "yFVF8ZGTEjNBP9xcdlMhRys8scJFrq2BgRI1QJAouRWM0YLGmIxTUCFEcZhZSjaOjFC4mgSjABT66+FoNREyw5NW"
        "eGxVFEprHJQpJO8woQiQcmi+5uIJ2HkvLaKn1kLlWjOWEE0tVSsu9A+Wh24qZUYnWvRvLvwFUEsDBBQAAAAAAAAA"
        "IVBRD9oCRQAAAEUAAABQAAAAcGhvdG9zL3IxLzFfYjFmZjljOGVhM2E3ODBiYWQwOWIzNDZjNDIzZDJkMGU0Njgx"
        "NTkyNjg3OWIxOGU4NDFkOTI4Mzc2YTk0NjY0MC5wbmeJUE5HDQoaCgAAAA1JSERSAAAAAQAAAAEIAgAAAJB3U94A"
        "AAAMSURBVHicY/jPwAAAAwEBAMn+ku8AAAAASUVORK5CYIJQSwMEFAAAAAAAAAAhUCCa202gAAAAoAAAAFAAAABw"
        "aG90b3MvcjEvMl9iZGZmMGUwOTQ0ZjAyMDg3OGJmYzI3N2U1OTc3YWU2YTU5ODQyMjgxMmI2OGNiZTY3NjIwYzZk"
        "ZTg1ZTQ1MDQ1LmpwZ//Y/+AAEEpGSUYAAQEBAGAAYAAA/9sAQwAIBgYHBgUIBwcHCQkICgwUDQwLCwwZEhMPFB0a"
        "Hx4dGhwcICQuJyAiLCMcHCg3KSwwMTQ0NB8nOT04MjwuMzQy/8AACwgAAQABAQERAP/EABQAAQAAAAAAAAAAAAAA"
        "AAAAAAn/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAA/AFTf/9lQSwMEFAAAAAAAAAAhUC1iEX4qAAAAKgAA"
        "AFEAAABwaG90b3MvcjIvMV9jOTBjZmY2NTk2NDVhMzEyYTI4ODA0OTY1ZjNkYmMzNDA2MTMzOGY3MjM0ZmY1ZDZk"
        "ZGIyYzU3ZTllYWRlYzE1LndlYnBSSUZGIgAAAFdFQlBWUDggFgAAADABAJ0BKgEAAQAOwP4lpAADcAAAAABQSwME"
        "FAAAAAAAAAAhUFEP2gJFAAAARQAAAFAAAABwaG90b3MvcjQvMV9iMWZmOWM4ZWEzYTc4MGJhZDA5YjM0NmM0MjNk"
        "MmQwZTQ2ODE1OTI2ODc5YjE4ZTg0MWQ5MjgzNzZhOTQ2NjQwLnBuZ4lQTkcNChoKAAAADUlIRFIAAAABAAAAAQgC"
        "AAAAkHdT3gAAAAxJREFUeJxj+M/AAAADAQEAyf6S7wAAAABJRU5ErkJgglBLAwQUAAAACAAAACFQWJKDvZ4AAAAD"
        "AQAAFAAAAGV4cG9ydC1tYW5pZmVzdC5qc29uVY7rCsIwDIXfJb83cWxM3KuIlNpms6xrS28q4rsb7LzlV/Ll5OTc"
        "YbR+4REGcGcbbe24mPmEdW6gglkZSRu8OusjzaVByXhkS4Ch2fV9u12rAo1yQs9GpZGuyrQRIcNn5e2FzvZVeRaY"
        "MkInifSkWxk73SKSpu3IcFEhKDMxYZOhiESSCcmtIb70rSuuMByO/8pfrkzmWknmcXyRxxNQSwECFAMUAAAACAAA"
        "ACFQ4kfFTUICAACLBAAACgAAAAAAAAAAAAAApIEAAAAAbGVkZ2VyLmNzdlBLAQIUAxQAAAAIAAAAIVBEy8k3/gAA"
        "AIcCAAAKAAAAAAAAAAAAAACkgWoCAABwaG90b3MuY3N2UEsBAhQDFAAAAAAAAAAhUFEP2gJFAAAARQAAAFAAAAAA"
        "AAAAAAAAAKSBkAMAAHBob3Rvcy9yMS8xX2IxZmY5YzhlYTNhNzgwYmFkMDliMzQ2YzQyM2QyZDBlNDY4MTU5MjY4"
        "NzliMThlODQxZDkyODM3NmE5NDY2NDAucG5nUEsBAhQDFAAAAAAAAAAhUCCa202gAAAAoAAAAFAAAAAAAAAAAAAA"
        "AKSBQwQAAHBob3Rvcy9yMS8yX2JkZmYwZTA5NDRmMDIwODc4YmZjMjc3ZTU5NzdhZTZhNTk4NDIyODEyYjY4Y2Jl"
        "Njc2MjBjNmRlODVlNDUwNDUuanBnUEsBAhQDFAAAAAAAAAAhUC1iEX4qAAAAKgAAAFEAAAAAAAAAAAAAAKSBUQUA"
        "AHBob3Rvcy9yMi8xX2M5MGNmZjY1OTY0NWEzMTJhMjg4MDQ5NjVmM2RiYzM0MDYxMzM4ZjcyMzRmZjVkNmRkYjJj"
        "NTdlOWVhZGVjMTUud2VicFBLAQIUAxQAAAAAAAAAIVBRD9oCRQAAAEUAAABQAAAAAAAAAAAAAACkgeoFAABwaG90"
        "b3MvcjQvMV9iMWZmOWM4ZWEzYTc4MGJhZDA5YjM0NmM0MjNkMmQwZTQ2ODE1OTI2ODc5YjE4ZTg0MWQ5MjgzNzZh"
        "OTQ2NjQwLnBuZ1BLAQIUAxQAAAAIAAAAIVBYkoO9ngAAAAMBAAAUAAAAAAAAAAAAAACkgZ0GAABleHBvcnQtbWFu"
        "aWZlc3QuanNvblBLBQYAAAAABwAHAKsCAABtBwAAAAA=",
    ),
    "photos-sample/receipt-1.png": (
        "b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640",
        69,
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSu"
        "QmCC",
    ),
    "photos-sample/receipt-2.jpg": (
        "bdff0e0944f020878bfc277e5977ae6a598422812b68cbe67620c6de85e45045",
        160,
        "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIs"
        "IxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAA"
        "AAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==",
    ),
    "photos-sample/receipt-3.webp": (
        "c90cff659645a312a28804965f3dbc34061338f7234ff5d6ddb2c57e9eadec15",
        42,
        "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA",
    ),
}


def _source_examples_dir():
    return os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "examples"
    )


def _sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def _read_bytes(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        raise MaterializeError("cannot read file: " + path)


def _text_example_paths(source_dir):
    rels = []
    for dirpath, dirnames, filenames in os.walk(source_dir):
        dirnames.sort()
        for name in sorted(filenames):
            if name.endswith(".pyc"):
                continue
            full = os.path.join(dirpath, name)
            if os.path.islink(full):
                continue
            rel = os.path.relpath(full, source_dir).replace(os.sep, "/")
            if rel in BINARY_EXAMPLES:
                continue
            rels.append(rel)
    return sorted(rels)


def _same_directory(source_dir, target_dir):
    if os.path.realpath(source_dir) == os.path.realpath(target_dir):
        return True
    try:
        return os.path.samefile(source_dir, target_dir)
    except OSError:
        return False


def _write_checked(target_path, rel, data):
    if os.path.islink(target_path) or (
        os.path.exists(target_path) and not os.path.isfile(target_path)
    ):
        raise MaterializeError("target path is not a regular file: " + rel)
    if os.path.isfile(target_path):
        if _read_bytes(target_path) == data:
            return "skipped"
        raise MaterializeError(
            "refusing to overwrite existing file with different bytes: " + rel
        )
    parent = os.path.dirname(target_path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(target_path, "wb") as handle:
        handle.write(data)
    return "written"


def decode_binary_example(rel):
    expected_sha, expected_size, encoded = BINARY_EXAMPLES[rel]
    try:
        data = base64.b64decode(encoded.encode("ascii"), validate=True)
    except (ValueError, TypeError):
        raise MaterializeError("embedded base64 is invalid: " + rel)
    if len(data) != expected_size:
        raise MaterializeError("embedded fixture size mismatch: " + rel)
    if _sha256_hex(data) != expected_sha:
        raise MaterializeError("embedded fixture sha256 mismatch: " + rel)
    return data


def materialize(out_dir):
    if not out_dir:
        raise MaterializeError("--out directory is required")
    source_dir = _source_examples_dir()
    if not os.path.isdir(source_dir):
        raise MaterializeError("source examples directory is missing: " + source_dir)
    target_dir = os.path.abspath(out_dir)
    if os.path.exists(target_dir) and not os.path.isdir(target_dir):
        raise MaterializeError("--out exists and is not a directory: " + out_dir)
    if not os.path.isdir(target_dir):
        os.makedirs(target_dir)
    same_dir = _same_directory(source_dir, target_dir)
    written = 0
    skipped = 0
    text_copied = 0
    if not same_dir:
        for rel in _text_example_paths(source_dir):
            data = _read_bytes(os.path.join(source_dir, *rel.split("/")))
            dest = os.path.join(target_dir, *rel.split("/"))
            if _write_checked(dest, rel, data) == "written":
                written += 1
                text_copied += 1
            else:
                skipped += 1
    for rel in sorted(BINARY_EXAMPLES):
        data = decode_binary_example(rel)
        dest = os.path.join(target_dir, *rel.split("/"))
        if _write_checked(dest, rel, data) == "written":
            written += 1
        else:
            skipped += 1
    return {
        "out": target_dir,
        "same_dir": same_dir,
        "text_copied": text_copied,
        "binaries": len(BINARY_EXAMPLES),
        "written": written,
        "skipped": skipped,
    }


def parse_args(argv):
    out = None
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--out":
            if out is not None or index + 1 >= len(argv):
                return None, "invalid --out option"
            out = argv[index + 1]
            index += 2
        elif arg in ("-h", "--help"):
            return None, "help"
        else:
            return None, "unknown argument: " + arg
    if out is None:
        return None, "--out is required"
    return out, None


def main(argv):
    out_dir, error = parse_args(argv)
    if error == "help":
        sys.stdout.write(USAGE)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        sys.stderr.write(USAGE)
        return 2
    try:
        summary = materialize(out_dir)
    except MaterializeError as exc:
        sys.stderr.write("error: " + str(exc) + "\n")
        return 1
    except OSError as exc:
        sys.stderr.write("error: cannot materialize examples: " + str(exc) + "\n")
        return 1
    sys.stdout.write(
        "materialized %d binary example(s) into %s (written=%d, skipped=%d, text_copied=%d, same_dir=%s)\n"
        % (
            summary["binaries"],
            out_dir.replace(os.sep, "/"),
            summary["written"],
            summary["skipped"],
            summary["text_copied"],
            "yes" if summary["same_dir"] else "no",
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
