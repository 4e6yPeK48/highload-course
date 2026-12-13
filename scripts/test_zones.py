import unittest

from zones import verify


class PlacementTest(unittest.TestCase):
    def test_scale_down(self):
        verify("search-api", 10, [4, 3, 3])
        with self.assertRaises(ValueError):
            verify("search-api", 10, [4, 4, 2])

    def test_rollout(self):
        verify("photo-worker", 33, [11, 11, 11])
        for replicas, ready in [(30, [11, 10, 9]), (33, [12, 11, 10]), (33, [11, 11, 10])]:
            with self.assertRaises(ValueError):
                verify("photo-worker", replicas, ready)


if __name__ == "__main__":
    unittest.main()
