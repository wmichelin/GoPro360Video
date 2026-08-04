# ReframeCore

The shared Metal + Swift library behind GoPro360Kit.

## Overview

``ReframeCore`` converts GoPro MAX dual-track `.360` footage into equirectangular video, reframes equirectangular frames into cinematic perspectives, parses GPMF gravity for horizon leveling, synthesizes camera keyframes from subject tracks, and exports Final Cut Pro XML.

## Topics

### Stitching

- ``GoProMaxDimensions``
- ``StitchEngine``
- ``VideoStitcher``
- ``GPMFLeveling``

### Reframing

- ``ReframeEngine``
- ``CameraPose``
- ``ReframeProjection``

### Tracking & FCP

- ``SubjectTracker``
- ``KeyframeSynthesis``
- ``FCPXMLExporter``
