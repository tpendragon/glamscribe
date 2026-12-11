# GlamScribe

Glamscribe allows volunteers to donate time on their GPU via the browser to transcribe IIIF materials with the smallest amount of energy possible from institutions around the world.

All of the output of those donations are freely available for download and use.

## Motivation

Nearly every institution I talk to is talking about how they need to generate better OCR and handwriting recognition for their digitized content, and their plan is to send it into a frontier model at a major cloud organization. They're interested in small models, but it's a lot harder to integrate from scratch just to do a few experiments, expensive to get a hold of video cards, and why not send a page to Gemini or ChatGPT with a small library?

I think that's a real shame. Most OCR is pretty cheap to run now, and if these materials are for our communities, maybe they'd be interested in supporting that effort. I hope GlamScribe provides a simple way to see what local OCR can do, a stable way for patrons and staff to participate in making collections accessible, and a brief moment for organizations to think about the organizations they could be beholden to if their primary experience expectations rely on gigantic extractive tech companies.

## How's it work?

I've collected a few representative sheets from a variety of languages, scripts, and formats. Those sheets were run through a frontier AI model to get a transcription, and then evals were generated for a wide variety of small AI transcription models. Those that turned out to have good results were converted to ONNX, optimized as much as possible, and then made accessible to `transformers.js` for contributors to run locally.

A (very - 10 MB) small model was then trained on a few thousand pages of various types to classify page script, material, layout type, if there's text, and orientation.

That model is run by volunteers as well which helps to "sort" a page into the smallest model possible, which volunteers then run to generate the transcription that folks see.

Volunteers also generate layout bounding boxes from PP-DocLayoutV3, which are used by some non-page models and generally stored and distributed as they may be useful in the future for doing things like identifying the location of images on a page.

The web server itself is just a small elixir application that distributes work, receives requests for manifests, and generates forks for IIIF manifests.

## Being Friendly

I will not contribute to the barrage of web scraping that is taking down GLAM institutions. Thus, this application will gather at most 1 manifest a second from institutions, cache/fork manifests for local delivery into viewers, and generally throttle requests to participating orgs/respect server feedback when told to back off. I manually approve every institution that gets added, if you want your org removed just get a hold of me.

## FAQ

1. Why do you want all this data? What are you going to do with it?
   * Motivations are above, and also I just wanna read some books. AI is ripping our communities apart, I'm interested in seeing if history and collaboration can help me feel connected to them again. All the data I have is available for folks to download, and I hope they do it. If there's something I can do to make that data more open, tell me.

1. Can I rely on this in production?
   * I'm not sure! I picked some stable technology, and made this as cheap to run as I could, but we're early days here. There's definitely a level of money where I'd stop running this. I think if you're largely interested in the output I'd download the data at regular intervals, but if you just want to take a gamble please feel free to hook the site up for patrons. If you add our annotation as a link in viewers the system will automatically enqueue its pages to be transcribed.

1. Why would you do this with AI?
   * I'm a lead software engineer in a world that's being overridden by these products. I wanted a way to push at the edges of what I'm going to see in the world, while also feeling as small an amount of guilt as possible. To do that I had something made that's tightly scoped, provides a public good, and will maybe prevent more data center usage than it uses. That's probably naive, but there we go.

## Contributing

This code is generated nearly 100% by AI products, and so is not built to be maintainable or contributed to. The outputs of the project
are useful, and the code is shared for the purposes of validating that nothing shady's going on. I'll accept issues and discussion on
how these outputs might be more useful to you, but I'd rather not encourage working on the code base itself, and so will not accept PRs.
If this project is useful on a wider scale than this, I'd love to collaborate on building a version that's good for the world and for the people working on it.
