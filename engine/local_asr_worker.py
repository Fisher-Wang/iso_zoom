#!/usr/bin/env python3
"""
IsoZoom On-Demand Local ASR + Speaker Diarization + Reusable Voiceprint Worker.
Communicates with IsoZoom over stdin/stdout newline-delimited JSON (0 open ports,
automatic exit on parent EOF).
"""
import json
import os
import pathlib
import sys
import tempfile
import time
import traceback

import numpy as np
import sherpa_onnx
import soundfile as sf
from mlx_audio.stt.utils import load_model as load_stt_model


def emit(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


LANG_MAP = {
    "zh": "Chinese",
    "chinese": "Chinese",
    "en": "English",
    "english": "English",
    "ja": "Japanese",
    "japanese": "Japanese",
    "ko": "Korean",
    "yue": "Cantonese",
}

HALLUCINATIONS = {
    "字幕由amara.org社区提供",
    "请不吝点赞订阅转发打赏支持明镜与点点栏目",
    "谢谢观看",
    "感谢观看",
    "thank you for watching.",
    "thank you for watching",
    "thanks for watching.",
    "subtitles by the amara.org community",
}


class LocalASRWorker:
    def __init__(self, models_dir: pathlib.Path, voiceprints_path: pathlib.Path, qwen_repo: str):
        self.models_dir = models_dir
        self.voiceprints_path = voiceprints_path
        self.qwen_repo = qwen_repo

        self.seg_model_path = str(models_dir / "sherpa-onnx-pyannote-segmentation-3-0" / "model.onnx")
        self.emb_model_path = str(models_dir / "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx")

        self.extractor = sherpa_onnx.SpeakerEmbeddingExtractor(
            sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=self.emb_model_path, num_threads=4)
        )
        self.diarizer = self._make_diarizer(min_on=0.25, min_off=0.45, threshold=0.65)
        self.qwen_model = None

        # Enrolled permanent speakers: name -> {"embedding": np.ndarray(192,), "samples": int}
        self.enrolled: dict[str, dict] = {}
        self.load_voiceprints()

        # Ephemeral session speakers for unrecognized voices ("说话人 A", "说话人 B", ...):
        # label -> {"sum_vec": np.ndarray, "weight": float}
        self.session_speakers: dict[str, dict] = {}
        self.next_session_index: int = 0
        self.session_cache_path = voiceprints_path.with_name("session_voiceprints.json")

    def _make_diarizer(self, min_on: float, min_off: float, threshold: float):
        cfg = sherpa_onnx.OfflineSpeakerDiarizationConfig(
            segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
                pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=self.seg_model_path),
                num_threads=4,
            ),
            embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=self.emb_model_path, num_threads=4),
            clustering=sherpa_onnx.FastClusteringConfig(num_clusters=-1, threshold=threshold),
            min_duration_on=min_on,
            min_duration_off=min_off,
        )
        return sherpa_onnx.OfflineSpeakerDiarization(cfg)

    def ensure_qwen(self, repo_override: str | None = None):
        target = (repo_override or self.qwen_repo).strip() or self.qwen_repo
        if self.qwen_model is None or target != self.qwen_repo:
            self.qwen_repo = target
            self.qwen_model = load_stt_model(self.qwen_repo)
        return self.qwen_model

    # ---------- Voiceprint Bank Persistence ----------

    def load_voiceprints(self) -> None:
        self.enrolled.clear()
        if not self.voiceprints_path.exists():
            return
        try:
            raw = json.loads(self.voiceprints_path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                for name, val in raw.items():
                    if isinstance(val, list):
                        v = np.array(val, dtype=np.float32)
                        norm = float(np.linalg.norm(v))
                        if norm > 1e-6:
                            self.enrolled[name] = {"embedding": v / norm, "samples": 1}
                    elif isinstance(val, dict) and "embedding" in val:
                        v = np.array(val["embedding"], dtype=np.float32)
                        norm = float(np.linalg.norm(v))
                        if norm > 1e-6:
                            self.enrolled[name] = {
                                "embedding": v / norm,
                                "samples": int(val.get("samples", 1)),
                            }
        except Exception:
            traceback.print_exc(file=sys.stderr)

    def save_voiceprints(self) -> None:
        self.voiceprints_path.parent.mkdir(parents=True, exist_ok=True)
        out = {}
        for name, info in sorted(self.enrolled.items()):
            out[name] = {
                "embedding": [round(float(x), 6) for x in info["embedding"].tolist()],
                "samples": int(info.get("samples", 1)),
            }
        tmp = self.voiceprints_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(out, indent=2, ensure_ascii=False), encoding="utf-8")
        os.chmod(tmp, 0o600)
        tmp.replace(self.voiceprints_path)

    def list_speakers_payload(self) -> list[dict]:
        return [
            {"name": name, "samples": int(info.get("samples", 1))}
            for name, info in sorted(self.enrolled.items())
        ]

    def reset_session(self) -> None:
        self.session_speakers.clear()
        self.next_session_index = 0
        if self.session_cache_path.exists():
            try:
                self.session_cache_path.unlink()
            except OSError:
                pass
        self.load_voiceprints()

    def _persist_session_speakers(self) -> None:
        try:
            self.session_cache_path.parent.mkdir(parents=True, exist_ok=True)
            payload = {}
            for lbl, info in self.session_speakers.items():
                u = info["sum_vec"] / (np.linalg.norm(info["sum_vec"]) + 1e-8)
                payload[lbl] = [round(float(x), 6) for x in u.tolist()]
            self.session_cache_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            os.chmod(self.session_cache_path, 0o600)
        except Exception:
            pass

    # ---------- Speaker Embedding & Matching ----------

    def compute_embedding(self, samples: np.ndarray, sr: int = 16000) -> np.ndarray | None:
        if len(samples) < int(0.45 * sr):
            return None
        stream = self.extractor.create_stream()
        stream.accept_waveform(sample_rate=sr, waveform=samples.astype(np.float32, copy=False))
        stream.input_finished()
        if not self.extractor.is_ready(stream):
            return None
        v = np.array(self.extractor.compute(stream), dtype=np.float32)
        norm = float(np.linalg.norm(v))
        if norm < 1e-6:
            return None
        return v / norm

    def _next_session_label(self) -> str:
        idx = self.next_session_index
        self.next_session_index += 1
        alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        if idx < 26:
            suffix = alphabet[idx]
        else:
            suffix = f"{alphabet[idx // 26 - 1]}{alphabet[idx % 26]}"
        return f"说话人 {suffix}"

    def match_or_assign_speaker(
        self, vec: np.ndarray | None, weight_sec: float = 2.0, enrolled_threshold: float = 0.36
    ) -> tuple[str, bool, float]:
        """Returns (speaker_label, is_enrolled, similarity)."""
        if vec is None:
            if self.session_speakers:
                last_lbl = next(reversed(self.session_speakers.keys()))
                return last_lbl, False, 0.0
            lbl = self._next_session_label()
            return lbl, False, 0.0

        # 1. Check permanent enrolled voiceprint bank
        if self.enrolled:
            best_name = None
            best_sim = -1.0
            second_sim = -1.0
            for name, info in self.enrolled.items():
                sim = float(np.dot(vec, info["embedding"]))
                if sim > best_sim:
                    second_sim = best_sim
                    best_sim = sim
                    best_name = name
                elif sim > second_sim:
                    second_sim = sim
            # Confident match either by absolute similarity >= threshold or clear margin on shorter/acoustic turns
            if best_name is not None and (
                best_sim >= enrolled_threshold or (best_sim >= 0.29 and (best_sim - second_sim) >= 0.065)
            ):
                return best_name, True, round(best_sim, 3)

        # 2. Match against ephemeral session speakers ("说话人 A", "说话人 B", ...)
        best_sess = None
        best_sess_sim = -1.0
        for lbl, info in self.session_speakers.items():
            c = info["sum_vec"] / (np.linalg.norm(info["sum_vec"]) + 1e-8)
            sim = float(np.dot(vec, c))
            if sim > best_sess_sim:
                best_sess_sim = sim
                best_sess = lbl

        if best_sess is not None and best_sess_sim >= 0.45:
            self.session_speakers[best_sess]["sum_vec"] += vec * max(0.5, weight_sec)
            self.session_speakers[best_sess]["weight"] += max(0.5, weight_sec)
            self._persist_session_speakers()
            return best_sess, False, round(best_sess_sim, 3)

        new_lbl = self._next_session_label()
        self.session_speakers[new_lbl] = {
            "sum_vec": vec.copy() * max(0.5, weight_sec),
            "weight": max(0.5, weight_sec),
        }
        self._persist_session_speakers()
        return new_lbl, False, 1.0

    # ---------- Enrollment & Session Promotion ----------

    def enroll_from_audio(self, name: str, audio_path: str) -> dict:
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("说话人姓名不能为空")
        audio, sr = self._read_mono_16k(audio_path)
        # Filter out silent frames so enrollment vector is pure speech
        frame = 1600  # 100ms
        voiced = []
        for i in range(0, len(audio) - frame + 1, frame):
            sl = audio[i : i + frame]
            if float(np.sqrt(np.mean(sl * sl))) >= 0.004:
                voiced.append(sl)
        speech = np.concatenate(voiced) if voiced else audio
        vec = self.compute_embedding(speech, sr)
        if vec is None:
            raise ValueError("音频过短或未检测到清晰人声（建议至少 3 秒人声）")

        self._upsert_enrolled_vector(clean_name, vec)
        return {"name": clean_name, "speakers": self.list_speakers_payload()}

    def promote_session_speaker(self, session_label: str, real_name: str) -> dict:
        clean_name = real_name.strip()
        if not clean_name:
            raise ValueError("说话人姓名不能为空")
        vec = None
        info = self.session_speakers.get(session_label)
        if info is not None:
            vec = info["sum_vec"] / (np.linalg.norm(info["sum_vec"]) + 1e-8)
            del self.session_speakers[session_label]
            self._persist_session_speakers()
        elif self.session_cache_path.exists():
            cached = json.loads(self.session_cache_path.read_text(encoding="utf-8"))
            if session_label in cached:
                arr = np.array(cached[session_label], dtype=np.float32)
                vec = arr / (np.linalg.norm(arr) + 1e-8)
                del cached[session_label]
                self.session_cache_path.write_text(json.dumps(cached, ensure_ascii=False), encoding="utf-8")
        if vec is None:
            raise ValueError(f"未找到当前会话中的 {session_label} 声纹缓存")
        self._upsert_enrolled_vector(clean_name, vec)
        return {"old_label": session_label, "new_name": clean_name, "speakers": self.list_speakers_payload()}

    def delete_speaker(self, name: str) -> dict:
        if name in self.enrolled:
            del self.enrolled[name]
            self.save_voiceprints()
        return {"speakers": self.list_speakers_payload()}

    def _upsert_enrolled_vector(self, name: str, vec: np.ndarray) -> None:
        if name in self.enrolled:
            old = self.enrolled[name]["embedding"]
            n = int(self.enrolled[name].get("samples", 1))
            merged = (old * min(n, 5) + vec) / (min(n, 5) + 1.0)
            merged = merged / (np.linalg.norm(merged) + 1e-8)
            self.enrolled[name] = {"embedding": merged, "samples": n + 1}
        else:
            self.enrolled[name] = {"embedding": vec / (np.linalg.norm(vec) + 1e-8), "samples": 1}
        self.save_voiceprints()

    # ---------- Qwen3-ASR Transcription ----------

    def _transcribe_slice(
        self, audio_slice: np.ndarray, language: str, hotwords: list[str], model_repo: str | None
    ) -> str:
        if len(audio_slice) < int(0.32 * 16000):
            return ""
        model = self.ensure_qwen(model_repo)
        qwen_lang = LANG_MAP.get(language.strip().lower()) if language else None
        kwargs = {}
        if qwen_lang:
            kwargs["language"] = qwen_lang
        if hotwords:
            kwargs["hotwords"] = hotwords
        res = model.generate(audio_slice, **kwargs)
        raw = (res.text if hasattr(res, "text") else str(res)).strip()
        cleaned = raw.replace("\r\n", " ").replace("\n", " ").strip()
        if not cleaned or cleaned.lower() in HALLUCINATIONS:
            return ""
        return cleaned

    def transcribe_live_chunk(
        self,
        wav_path: str,
        chunk_start: float,
        chunk_end: float,
        language: str,
        hotwords: list[str],
        model_repo: str | None,
    ) -> list[dict]:
        audio, sr = self._read_mono_16k(wav_path)
        dur = len(audio) / float(sr)
        if dur < 0.35:
            return []

        # If chunk >= 3.2s, check pyannote segmentation in case 2 people spoke back-to-back in one chunk
        sub_turns = []
        if dur >= 3.2:
            diar = self.diarizer.process(audio).sort_by_start_time()
            for r in diar:
                if (r.end - r.start) >= 0.4:
                    sub_turns.append((float(r.start), float(r.end), r.speaker))

        if len(sub_turns) <= 1:
            vec = self.compute_embedding(audio, sr)
            spk, is_enr, sim = self.match_or_assign_speaker(vec, weight_sec=dur)
            txt = self._transcribe_slice(audio, language, hotwords, model_repo)
            if not txt:
                return []
            return [
                {
                    "start": round(chunk_start, 2),
                    "end": round(chunk_end, 2),
                    "speaker": spk,
                    "is_enrolled": is_enr,
                    "confidence": sim,
                    "text": txt,
                }
            ]

        # Merge adjacent sub-turns with identical local cluster id
        merged = []
        for s0, e0, cid in sub_turns:
            if merged and merged[-1][2] == cid and (s0 - merged[-1][1]) <= 1.2:
                merged[-1] = (merged[-1][0], e0, cid)
            else:
                merged.append((s0, e0, cid))

        results = []
        for s0, e0, _ in merged:
            i0 = max(0, int((s0 - 0.08) * sr))
            i1 = min(len(audio), int((e0 + 0.12) * sr))
            sl = audio[i0:i1]
            vec = self.compute_embedding(sl, sr)
            spk, is_enr, sim = self.match_or_assign_speaker(vec, weight_sec=(e0 - s0))
            txt = self._transcribe_slice(sl, language, hotwords, model_repo)
            if txt:
                results.append(
                    {
                        "start": round(chunk_start + s0, 2),
                        "end": round(chunk_start + e0, 2),
                        "speaker": spk,
                        "is_enrolled": is_enr,
                        "confidence": sim,
                        "text": txt,
                    }
                )
        return results

    def transcribe_full_file(
        self,
        req_id: str,
        wav_path: str,
        language: str,
        hotwords: list[str],
        model_repo: str | None,
    ) -> list[dict]:
        self.reset_session()
        audio, sr = self._read_mono_16k(wav_path)
        total_sec = len(audio) / float(sr)
        if total_sec < 0.4:
            return []

        emit({"id": req_id, "event": "progress", "text": "正在进行全局声纹分离与说话人聚类..."})

        # Diarize in 15-minute windows so 2-3 hour meetings maintain fast O(N) clustering & low RAM
        window_sec = 900.0
        turns = []
        win_start = 0.0
        while win_start < total_sec:
            win_end = min(total_sec, win_start + window_sec)
            w0, w1 = int(win_start * sr), int(win_end * sr)
            win_audio = audio[w0:w1]
            raw = self.diarizer.process(win_audio).sort_by_start_time()

            # Duration-weighted cluster embeddings within this window
            cluster_acc: dict[int, tuple[np.ndarray, float]] = {}
            for r in raw:
                i0, i1 = max(0, int(r.start * sr)), min(len(win_audio), int(r.end * sr))
                if i1 - i0 >= int(0.7 * sr):
                    v = self.compute_embedding(win_audio[i0:i1], sr)
                    if v is not None:
                        w = (i1 - i0) / float(sr)
                        if r.speaker in cluster_acc:
                            prev_v, prev_w = cluster_acc[r.speaker]
                            cluster_acc[r.speaker] = (prev_v + v * w, prev_w + w)
                        else:
                            cluster_acc[r.speaker] = (v * w, w)

            cluster_labels: dict[int, tuple[str, bool, float]] = {}
            for cid, (acc_v, acc_w) in cluster_acc.items():
                u = acc_v / (np.linalg.norm(acc_v) + 1e-8)
                cluster_labels[cid] = self.match_or_assign_speaker(u, weight_sec=acc_w)

            for r in raw:
                if (r.end - r.start) < 0.32:
                    continue
                i0, i1 = max(0, int(r.start * sr)), min(len(win_audio), int(r.end * sr))
                spk, is_enr, sim = cluster_labels.get(r.speaker, ("说话人", False, 0.0))

                # Segment-level direct voiceprint check on >= 2.5s turns to prevent cluster-merge errors
                if (i1 - i0) >= int(2.5 * sr) and self.enrolled:
                    sv = self.compute_embedding(win_audio[i0:i1], sr)
                    if sv is not None:
                        best_n, best_s = max(
                            ((n, float(np.dot(sv, info["embedding"]))) for n, info in self.enrolled.items()),
                            key=lambda x: x[1],
                        )
                        if best_s >= max(0.38, sim + 0.05):
                            spk, is_enr, sim = best_n, True, round(best_s, 3)

                abs_s = win_start + float(r.start)
                abs_e = win_start + float(r.end)
                # Merge consecutive turns of the same speaker up to ~26s
                if (
                    turns
                    and turns[-1]["speaker"] == spk
                    and (abs_s - turns[-1]["end"]) <= 1.6
                    and (abs_e - turns[-1]["start"]) <= 26.0
                ):
                    turns[-1]["end"] = abs_e
                    turns[-1]["confidence"] = max(turns[-1]["confidence"], sim)
                else:
                    turns.append(
                        {
                            "start": abs_s,
                            "end": abs_e,
                            "speaker": spk,
                            "is_enrolled": is_enr,
                            "confidence": sim,
                        }
                    )
            win_start = win_end

        if not turns:
            return []

        emit({"id": req_id, "event": "progress", "text": f"正在加载 Qwen3-ASR 模型（共 {len(turns)} 段发言）..."})
        self.ensure_qwen(model_repo)

        final_segments = []
        for idx, t in enumerate(turns):
            mm, ss = divmod(int(t["start"]), 60)
            emit(
                {
                    "id": req_id,
                    "event": "progress",
                    "index": idx + 1,
                    "total": len(turns),
                    "text": f"正在转写 {idx + 1}/{len(turns)}（{mm:02d}:{ss:02d} · {t['speaker']}）...",
                }
            )
            i0 = max(0, int((t["start"] - 0.08) * sr))
            i1 = min(len(audio), int((t["end"] + 0.14) * sr))
            txt = self._transcribe_slice(audio[i0:i1], language, hotwords, model_repo)
            if not txt:
                continue
            seg = {
                "start": round(t["start"], 2),
                "end": round(t["end"], 2),
                "speaker": t["speaker"],
                "is_enrolled": t["is_enrolled"],
                "confidence": t["confidence"],
                "text": txt,
            }
            final_segments.append(seg)
            emit({"id": req_id, "event": "segment", "segment": seg})

        return final_segments

    @staticmethod
    def _read_mono_16k(path_str: str) -> tuple[np.ndarray, int]:
        data, sr = sf.read(path_str, dtype="float32", always_2d=False)
        if data.ndim == 2:
            data = data.mean(axis=1)
        if sr != 16000:
            # Simple linear resampling fallback (Swift side already passes 16 kHz mono WAV)
            duration = len(data) / float(sr)
            target_len = int(duration * 16000)
            if target_len > 0:
                x_old = np.linspace(0.0, 1.0, num=len(data), endpoint=False)
                x_new = np.linspace(0.0, 1.0, num=target_len, endpoint=False)
                data = np.interp(x_new, x_old, data).astype(np.float32)
            sr = 16000
        return data, sr


def parse_hotwords(raw) -> list[str]:
    if isinstance(raw, list):
        return [str(x).strip() for x in raw if str(x).strip()]
    if isinstance(raw, str):
        for sep in ["，", ";", "；", "\n"]:
            raw = raw.replace(sep, ",")
        return [x.strip() for x in raw.split(",") if x.strip()]
    return []


def main() -> None:
    if len(sys.argv) < 3:
        sys.stderr.write("Usage: local_asr_worker.py <models_dir> <voiceprints_json> [qwen_repo]\n")
        sys.exit(1)

    models_dir = pathlib.Path(sys.argv[1])
    vp_path = pathlib.Path(sys.argv[2])
    qwen_repo = sys.argv[3] if len(sys.argv) >= 4 else "mlx-community/Qwen3-ASR-1.7B-8bit"

    worker = LocalASRWorker(models_dir=models_dir, voiceprints_path=vp_path, qwen_repo=qwen_repo)
    emit({"event": "ready", "speakers": worker.list_speakers_payload()})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req_id = ""
        try:
            req = json.loads(line)
            req_id = str(req.get("id", ""))
            cmd = req.get("cmd", "")

            if cmd == "ping":
                emit({"id": req_id, "ok": True, "speakers": worker.list_speakers_payload()})
            elif cmd == "reset_session":
                worker.reset_session()
                emit({"id": req_id, "ok": True, "speakers": worker.list_speakers_payload()})
            elif cmd == "list_speakers":
                worker.load_voiceprints()
                emit({"id": req_id, "ok": True, "speakers": worker.list_speakers_payload()})
            elif cmd == "enroll_speaker":
                res = worker.enroll_from_audio(req["name"], req["wav_path"])
                emit({"id": req_id, "ok": True, **res})
            elif cmd == "promote_session_speaker":
                res = worker.promote_session_speaker(req["session_label"], req["real_name"])
                emit({"id": req_id, "ok": True, **res})
            elif cmd == "delete_speaker":
                res = worker.delete_speaker(req["name"])
                emit({"id": req_id, "ok": True, **res})
            elif cmd == "transcribe_live_chunk":
                hw = parse_hotwords(req.get("hotwords", ""))
                segs = worker.transcribe_live_chunk(
                    wav_path=req["wav_path"],
                    chunk_start=float(req.get("chunk_start", 0.0)),
                    chunk_end=float(req.get("chunk_end", 0.0)),
                    language=str(req.get("language", "zh")),
                    hotwords=hw,
                    model_repo=req.get("model"),
                )
                emit({"id": req_id, "ok": True, "segments": segs})
            elif cmd == "transcribe_file":
                hw = parse_hotwords(req.get("hotwords", ""))
                segs = worker.transcribe_full_file(
                    req_id=req_id,
                    wav_path=req["wav_path"],
                    language=str(req.get("language", "zh")),
                    hotwords=hw,
                    model_repo=req.get("model"),
                )
                emit({"id": req_id, "ok": True, "segments": segs})
            elif cmd == "shutdown":
                emit({"id": req_id, "ok": True})
                break
            else:
                emit({"id": req_id, "ok": False, "error": f"Unknown cmd: {cmd}"})
        except Exception as e:
            traceback.print_exc(file=sys.stderr)
            emit({"id": req_id, "ok": False, "error": str(e)})


if __name__ == "__main__":
    main()
