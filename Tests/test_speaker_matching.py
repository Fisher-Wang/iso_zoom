"""Run with IsoZoom's local_engine/.venv/bin/python -m unittest discover -s Tests."""
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import numpy as np

from engine.local_asr_worker import LocalASRWorker


def voice(similarity):
    return np.array([similarity, (1 - similarity**2) ** 0.5], dtype=np.float32)


class SpeakerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        # No model downloads or access to the user's actual voiceprint bank.
        self.worker = w = LocalASRWorker.__new__(LocalASRWorker)
        w.voiceprints_path = Path(folder.name) / "voiceprints.json"
        w.session_cache_path = Path(folder.name) / "session.json"
        w.enrolled = {"Alex": {"embedding": voice(1), "samples": 1}}
        w.save_voiceprints()
        w.session_speakers = {}
        w.reset_session()

    def test_weak_or_ambiguous_winner_stays_anonymous(self):
        w = self.worker
        for score in (0.30, 0.39, 0.48):
            self.assertFalse(w.match_or_assign_speaker(voice(score), 8)[1])
        w.enrolled["Sam"] = {"embedding": voice(0.94)}
        self.assertFalse(w.match_or_assign_speaker(voice(1), 8)[1])
        self.assertEqual(w.match_or_assign_speaker(voice(0.72), 8)[:2], ("Sam", True))

    def test_short_or_missing_voice_never_inherits_a_name_or_previous_label(self):
        w = self.worker
        w.match_or_assign_speaker(voice(0), 5)
        for vec, seconds in [(None, 4), (voice(1), 0.8)]:
            self.assertEqual(w.match_or_assign_speaker(vec, seconds), ("待确认", False, 0.0))
        self.assertFalse(w.match_or_assign_speaker(voice(0.55), 2)[1])
        self.assertTrue(w.match_or_assign_speaker(voice(0.55), 4)[1])
        self.assertEqual(len(w.session_speakers), 1)

    def test_padded_live_reply_does_not_count_silence_as_speech(self):
        w = self.worker
        w._read_mono_16k = lambda _: (np.r_[np.ones(16000), np.zeros(32000)], 16000)
        w._transcribe_slice = lambda *_: "OK"
        w.compute_embedding = Mock(return_value=voice(1))
        result, = w.transcribe_live_chunk("", 0, 3, "zh", [], None)
        self.assertEqual(result["speaker"], "待确认")
        self.assertFalse(result["is_enrolled"])
        w.compute_embedding.assert_not_called()

    @patch("engine.local_asr_worker.emit")
    def test_batch_does_not_propagate_name_across_a_mixed_cluster(self, _):
        w = self.worker
        turns = [SimpleNamespace(start=i, end=i + 5, speaker=0) for i in (0, 5, 10)]
        w.diarizer = Mock()
        w.diarizer.process.return_value.sort_by_start_time.return_value = turns
        w._read_mono_16k = lambda _: (np.ones(15 * 16000), 16000)
        w.compute_embedding = Mock(side_effect=[voice(1), voice(0.39), voice(1)])
        w._transcribe_slice = lambda *_: "Test"
        w.ensure_qwen = Mock()
        result = w.transcribe_full_file("1", "", "zh", [], None)
        self.assertEqual([s["speaker"] for s in result], ["Alex", "说话人 A", "Alex"])

    def test_overlapping_turns_do_not_name_or_enroll_either_voice(self):
        w = self.worker
        w._read_mono_16k = lambda _: (np.ones(16000 * 8), 16000)
        w.diarizer = Mock()
        w.diarizer.process.return_value.sort_by_start_time.return_value = [
            SimpleNamespace(start=0, end=7, speaker=0),
            SimpleNamespace(start=3, end=5, speaker=1),
        ]
        w._transcribe_slice = lambda *_: "Test"
        w.compute_embedding = Mock(return_value=voice(1))
        chunks = w.transcribe_live_chunk("", 0, 8, "zh", [], None)
        self.assertEqual([s["speaker"] for s in chunks], ["待确认", "待确认"])
        self.assertEqual(w.session_speakers, {})
        w.compute_embedding.assert_not_called()

    def test_conflicting_promotion_preserves_both_the_bank_and_retry_sample(self):
        w = self.worker
        label = w.match_or_assign_speaker(voice(0.12), 6)[0]
        original = w.voiceprints_path.read_bytes(), w.session_cache_path.read_bytes()
        with self.assertRaises(ValueError):
            w.promote_session_speaker(label, "Alex")
        self.assertEqual((w.voiceprints_path.read_bytes(), w.session_cache_path.read_bytes()), original)
        w.promote_session_speaker(label, "Sam")
        self.assertEqual(w.match_or_assign_speaker(voice(0.12), 6)[:2], ("Sam", True))

    def test_reject_silent_and_mixed_enrollments(self):
        w = self.worker
        w._read_mono_16k = lambda _: (np.zeros(16000 * 10), 16000)
        with self.assertRaises(ValueError):
            w.enroll_from_audio("Sam", "")
        w._read_mono_16k = lambda _: (np.ones(16000 * 6), 16000)
        w.compute_embedding = Mock(side_effect=[voice(0), voice(1)])
        with self.assertRaises(ValueError):
            w.enroll_from_audio("Sam", "")
        self.assertNotIn("Sam", w.enrolled)
        w.compute_embedding = Mock(return_value=voice(0))
        w.enroll_from_audio("Sam", "")
        self.assertEqual(w.list_speakers_payload()[-1], {"name": "Sam", "samples": 1})

    def test_transcribe_slice_scales_max_tokens_and_preserves_native_auto_language(self):
        w = self.worker
        model = Mock()
        w.ensure_qwen = Mock(return_value=model)

        # Default language="" omits forced language prefix so Qwen3-ASR's native
        # `language None` no-speech detection and bilingual code-switching stay active.
        model.generate.return_value = SimpleNamespace(text="OK OK，我可以 share 一下。")
        out = w._transcribe_slice(np.ones(16000 * 2, dtype=np.float32), "", ["robo-rsi"], None)
        self.assertEqual(out, "OK OK，我可以 share 一下。")
        model.generate.assert_called_once()
        _, kwargs = model.generate.call_args
        self.assertEqual(kwargs["max_tokens"], 52)
        self.assertNotIn("language", kwargs)
        self.assertNotIn("repetition_penalty", kwargs)

        # When Qwen3-ASR natively returns empty text (`language None`) on noise,
        # live chunk emits nothing and does not allocate a phantom session speaker.
        model.generate.reset_mock()
        model.generate.return_value = SimpleNamespace(text="")
        w._read_mono_16k = lambda _: (np.ones(16000 * 2, dtype=np.float32), 16000)
        w.compute_embedding = Mock(return_value=voice(0.2))
        segs = w.transcribe_live_chunk("", 83.79, 85.73, "", [], None)
        self.assertEqual(segs, [])
        self.assertEqual(w.session_speakers, {})
        w.compute_embedding.assert_not_called()


if __name__ == "__main__":
    unittest.main()
