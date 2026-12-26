**Nightfall-Endgame-IE.txt** is copied as-is from `presets/CrinEar Nightfall/Nightfall · Endgame IE.txt`
in SamLin0615/headphone-eq, listening-engine branch at `b6fa7f3`.

**presets.json**, **headphones.json**, **profiles.json**, and **working-presets.json** are synthetic
OnlyEQ data-folder fixtures. No AR3000 preset file was checked into the available headphone-eq branches.
The AR3000 and Nightfall loudness numbers follow the worked example in that repo's `TestRunner.swift`;
these files are not Sam's personal presets or hardware identifiers.

**Preset Library/** is the complete checked-in preset folder (16 APO text files and its
README) from SamLin0615/headphone-eq at `35fc639`. The upstream folder contains no AR3000
text file.

**gapless-{a,b,reference}.flac** are synthetic mono, 48 kHz, 16-bit PCM sweeps.
The two tracks split the same 9,600-sample signal at sample 4,631 (seven samples
into a 512-frame buffer). The unsplit file is the sample-by-sample reference.
The source is FFmpeg's `aevalsrc=0.7*sin(2*PI*(210*t+1800*t*t)):s=48000:d=0.2`,
encoded with `-sample_fmt s16`; the split uses `atrim=end_sample=4631` and
`atrim=start_sample=4631,asetpts=PTS-STARTPTS`.
