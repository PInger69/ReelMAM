from PIL import Image, ImageDraw, ImageFont
from pathlib import Path
import subprocess, sys
if len(sys.argv) != 2:
    raise SystemExit("Usage: python3 make_fixture.py TEST_OUTPUT_DIRECTORY")
p = Path(sys.argv[1]).resolve()
p.mkdir(parents=True, exist_ok=True)
for i,symbol in enumerate(['🚗','👷','🌲']):
    im=Image.new('RGB',(512,320),(225,230,230))
    stamp=Image.new('RGBA',(180,180)); draw=ImageDraw.Draw(stamp)
    for size in (160,128,96,64):
        try:
            font=ImageFont.truetype('/System/Library/Fonts/Apple Color Emoji.ttc',size)
            draw.text((90,85),symbol,font=font,anchor='mm',embedded_color=True)
            break
        except OSError:pass
    assert stamp.getbbox()
    stamp=stamp.crop(stamp.getbbox());stamp.thumbnail((180,180));stamp=stamp.resize((int(stamp.width*1.5),int(stamp.height*1.5)),Image.Resampling.LANCZOS)
    im.paste(stamp,((512-stamp.width)//2,(320-stamp.height)//2),stamp)
    im.save(p/f'frame{i}.png')
with (p/'sequence.ffconcat').open('w') as f:
 for i,duration in [(0,6),(1,6),(2,6)]: f.write(f"file 'frame{i}.png'\nduration {duration}\n")
 f.write("file 'frame2.png'\n")
subprocess.run(['ffmpeg','-v','error','-y','-f','concat','-safe','0','-i',str(p/'sequence.ffconcat'),'-t','18','-r','24','-c:v','prores_ks','-profile:v','0','-pix_fmt','yuv422p10le','-timecode','01:00:00:00',str(p/'C0001.mov')],check=True)
