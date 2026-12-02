"""Validate consumer Git and asset acquisitions using the shared transport.

These adapters are outside the build closure. They keep origin and immutable
content checks at the transfer boundary, before a control or install is used.
"""
from pathlib import Path
import re
import fetch_transport_core as transport


def origin_url(repo, origin):
    remotes=transport.command(['git','remote'],cwd=repo).decode().splitlines()
    if origin in remotes:
        return transport.command(['git','remote','get-url',origin],cwd=repo).decode().strip()
    return str(origin)


def tag_commit(repo, origin, tag):
    url=origin_url(repo,origin)
    def validate(raw):
        refs={}
        for line in raw.decode().splitlines():
            parts=line.split()
            transport.require(len(parts)==2 and re.fullmatch('[0-9a-f]{40}',parts[0]),'invalid origin tag response')
            transport.require(parts[1] in ('refs/tags/'+tag,'refs/tags/'+tag+'^{}') and parts[1] not in refs,'unexpected origin tag reference')
            refs[parts[1]]=parts[0]
        transport.require('refs/tags/'+tag in refs,'tag not found on the origin')
    raw=transport.consumer_acquire('git:'+url+'#refs/tags/'+tag,
        lambda:transport.command(['git','ls-remote',origin,'refs/tags/'+tag,'refs/tags/'+tag+'^{}'],cwd=repo),
        validate,pin=dict(tag=tag,origin=url))
    refs={line.split()[1]:line.split()[0] for line in raw.decode().splitlines()}
    return refs.get('refs/tags/'+tag+'^{}',refs['refs/tags/'+tag])


def fetch_commit(repo, origin, commit, refspec=None):
    url=origin_url(repo,origin)
    def validate(_):
        actual=transport.command(['git','rev-parse',(refspec.split(':')[-1] if refspec else commit)+'^{commit}'],cwd=repo).decode().strip()
        transport.require(actual==commit,'fetched Git commit differs')
        transport.command(['git','fsck','--no-reflogs','--no-dangling',commit],cwd=repo)
    return transport.consumer_acquire('git:'+url+'#'+commit,
        lambda:transport.command(['git','fetch','--no-tags','--quiet',origin,refspec or commit],cwd=repo),
        validate,pin=commit)


def assets(tag, destination, base, installer, names):
    destination=Path(destination);destination.mkdir(parents=True)
    # The release API advertises content digests; all nine objects also pass
    # the aggregate protocol before promotion. No response is accepted unpinned.
    api='https://api.github.com/repos/'+installer.REPOSITORY.removeprefix('https://github.com/')
    def validate(value):
        transport.require(value.get('tag_name')==tag and value.get('draft') is False and
                          value.get('prerelease') is tag.startswith('rehearsal-p3-'),'release identity differs')
        rows=value.get('assets',[])
        transport.require(len({r['name'] for r in rows})==len(rows),'duplicate release asset')
        for name in names:
            selected=[r for r in rows if r.get('name')==name]
            transport.require(len(selected)==1 and re.fullmatch('sha256:[0-9a-f]{64}',selected[0].get('digest','')),'missing pinned release asset: '+name)
    info=installer.protocol_json(api+'/releases/tags/'+tag,validate,dict(tag=tag,names=list(names)))
    for name in names:
        sha=next(r['digest'][7:] for r in info['assets'] if r['name']==name)
        (destination/name).write_bytes(installer.download(base+'/'+tag+'/'+name,expected=sha))
