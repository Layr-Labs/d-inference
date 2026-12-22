import unittest
from compare_selective_kv import IDENTITIES, compare


class FullRetentionTests(unittest.TestCase):
    def setUp(self):
        self.control = dict.fromkeys(IDENTITIES, 'a' * 64)
        self.control.update(status='observed', inconclusiveReasons=[], resolvedBackend='contiguous',
                            concurrency=1, mtpEnabled=False, cacheMode='off', scope='ordinary_teacher_forced_scores',
                            peakMLXMemoryBytes=10, meanForcedTokenNLL=1, kvCapacityBytes=128,
                            gemmaOptimizations={'fused': True}, kvQuantization='native', selectiveKVMode='0',
                            plainTop1=[2, 3], diagnostic={'records': [1, 2]})
        self.full = dict(self.control, selectiveKVMode='full', selectiveKVStatistics={
            'sequenceLayers': 1, 'pruningEvents': 0, 'tokenEntriesRemoved': 0})

    def test_exact(self):
        self.assertEqual(compare(self.control, self.full)['top1_agreement'], 1)

    def test_mismatch(self):
        for change in [dict(plainTop1=[2, 4]), dict(diagnostic={'records': [1, 3]}),
                       dict(selectiveKVMode='half'), dict(kvCapacityBytes=64),
                       dict(selectiveKVStatistics={'sequenceLayers': 1, 'tokenEntriesRemoved': 1})]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                compare(self.control, dict(self.full, **change))
