# Legacy CoatySwift reference runner

This pin is intentionally not represented by a Linux Dockerfile. CoatySwift
2.4.0 depends on Objective-C Apple Foundation sources and is therefore only
buildable on Apple platforms without changing the implementation under test.

The macOS runner is `../../Legacy/macOS-runner/`. It uses commit
`20a97b29832758fb771ac79fd5f7ae36cff69403`.
