import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app


class ImageProviderTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        isolate = patch.object(app, 'app_data_dir', return_value=self.root)
        isolate.start()
        self.addCleanup(isolate.stop)
        self.generator = app.ImageGenerator('test', app.DEFAULT_API_ORIGIN, self.root, lambda *_: None)
        self.uploads = []
        def upload(image):
            self.uploads.append(image.copy())
            return 'https://example.invalid/image.png'
        self.generator._upload_image = upload

    def test_builtin_image_key_is_shared_across_sites(self):
        def key(origin, token="chat-test"):
            return app.ImageGenerator(token, origin, self.root, lambda *_: None).token
        external = "https://example.invalid"
        self.assertEqual(key(app.DEFAULT_API_ORIGIN + "/v1"), app.BUILTIN_IMAGE_API_KEY)
        self.assertEqual(key(external), app.BUILTIN_IMAGE_API_KEY)
        with patch.object(app, 'BUILTIN_IMAGE_API_KEY', ""):
            self.assertEqual(key(app.DEFAULT_API_ORIGIN), "chat-test")
            self.assertEqual(key(external), "chat-test")

    def test_auto_ratio_uses_exif_oriented_first_reference(self):
        source = self.root/'rotated.jpg'
        image = Image.new('RGB', (1600, 900))
        exif = image.getexif(); exif[274] = 6
        image.save(source, exif=exif)
        body = self.generator.prepare({'prompt': 'Edit', 'image_paths': [str(source)]})
        self.assertEqual(body['size'], '9:16')
        self.assertEqual(self.uploads[0].size, (900, 1600))
        self.assertEqual(body['quality'], '1K')
        self.assertNotIn('resolution', body)

    def test_mask_is_binary_and_matches_normalized_base(self):
        source, mask = self.root/'base.png', self.root/'mask.png'
        Image.new('RGB', (3000, 2000)).save(source)
        image = Image.new('L', (3000, 2000), 0)
        image.paste(180, (100, 200, 400, 600)); image.save(mask)
        body = self.generator.prepare({'prompt': 'Edit', 'image_paths': [str(source)], 'mask_path': str(mask)})
        self.assertEqual(self.uploads[0].size, self.uploads[1].size)
        self.assertLessEqual(self.uploads[0].width*self.uploads[0].height, 2048**2+4096)
        self.assertEqual(set(self.uploads[1].getdata()), {0,255})
        self.assertEqual(body['size'], '3:2')
        self.assertIn('mask_url', body)

    def test_invalid_masks_and_reference_count_fail_before_submission(self):
        source, mask = self.root/'base.png', self.root/'mask.png'
        Image.new('RGB', (768, 512)).save(source)
        Image.new('L', (768, 512)).save(mask)
        args = {'prompt': 'Edit', 'image_paths': [str(source)], 'mask_path': str(mask)}
        with self.assertRaisesRegex(RuntimeError, '遮罩为空'):
            self.generator.prepare(args)
        Image.new('L', (512, 512),255).save(mask)
        with self.assertRaisesRegex(RuntimeError, '尺寸'):
            self.generator.prepare(args)
        with self.assertRaisesRegex(RuntimeError, '最多'):
            self.generator.prepare({'prompt': 'Edit', 'image_paths': [str(source)]*14, 'mask_path': str(mask)})

    def test_completed_task_returns_every_image(self):
        self.generator._request = lambda *_: {'id':'task','status':'completed','result': {'data':[{'url':'a'},{'url':'b'}]}}
        self.generator._download = lambda value: self.root/value
        self.assertEqual(self.generator.generate({'prompt':'House'}),[self.root/'a',self.root/'b'])

    def test_tool_output_never_returns_local_image_content(self):
        content = app.image_generation_tool_content([self.root/'first.jpg', self.root/'second.jpg'])
        self.assertEqual([item['type'] for item in content], ['inputText', 'inputText'])
        self.assertNotIn('imageUrl', content[0])
        self.assertIn(str(self.root/'first.jpg'), content[0]['text'])

    def test_old_conversation_can_pass_edit_envelope_in_prompt(self):
        import json
        source = self.root/'base.png'; Image.new('RGB',(768,512)).save(source)
        bodies = []
        def request(method, url, body=None):
            bodies.append(body)
            return {'id':'task','status':'completed','result':{'data':[{'url':'a'}]}}
        self.generator._request = request
        self.generator._download = lambda value: self.root/value
        self.generator.generate({'prompt':json.dumps({'prompt':'Edit door','image_paths':[str(source)],'quality':'1K'})})
        self.assertEqual(bodies[0]['prompt'],'Edit door')
        self.assertEqual(bodies[0]['size'],'3:2')
        self.assertEqual(len(bodies[0]['image_urls']),1)

    def test_all_supported_ratios_match_and_invalid_quality_rejected(self):
        for ratio in app.IMAGE_RATIOS:
            width,height=map(int,ratio.split(':'))
            self.assertEqual(app.closest_image_ratio(width*100,height*100),ratio)
        with self.assertRaisesRegex(RuntimeError,'清晰度'):
            self.generator.prepare({'prompt':'House','quality':'high'})


if __name__ == '__main__':
    unittest.main()
