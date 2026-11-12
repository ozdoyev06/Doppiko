import React from 'react';
import {Composition} from 'remotion';
import {DoppikoFilm, GeneratedKeyframe} from './DoppikoFilm';

export const RemotionRoot: React.FC = () => (
  <>
  <Composition
    id="DoppikoLaunch"
    component={DoppikoFilm}
    durationInFrames={1260}
    fps={30}
    width={1920}
    height={1080}
  />
  <Composition
    id="DoppikoLaunch60"
    component={DoppikoFilm}
    durationInFrames={2520}
    fps={60}
    width={1920}
    height={1080}
  />
  {[0, 1, 2, 3].map((index) => (
    <Composition
      key={index}
      id={`Keyframe0${index + 1}`}
      component={GeneratedKeyframe}
      defaultProps={{index}}
      durationInFrames={120}
      fps={30}
      width={1920}
      height={1080}
    />
  ))}
  </>
);
