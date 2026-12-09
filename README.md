###### Redis docker init

The image holds the pod start-up scripts and the `redis-node-finder` binary.

* `make push-to-kind` builds the image and loads it into a kind cluster.
* `make push TAG=<tag>` builds `$(REGISTRY)/redis-init:<tag>_<os>_<arch>` and pushes it.

### redis-node-finder

The Dockerfile builds `redis-node-finder` from source on GitHub
(`https://github.com/kubedb/redis-node-finder`), pinned to a commit in `NODE_FINDER_REF`.
It is the head of kubedb/redis-node-finder#57 (distributed Redis / DC-DR) until a release
carries those changes.

To build another version, pass a commit, branch, tag or pull request ref:

```bash
make push TAG=<tag> NODE_FINDER_REF=<commit>
make push TAG=<tag> NODE_FINDER_REF=refs/pull/57/head
```

Check the binary in a built image:

```bash
docker run --rm --entrypoint /tmp/scripts/redis-node-finder <image> version
```
