import asyncio
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "agent"))
from team_host import Store, make_app


class TeamHostTests(unittest.IsolatedAsyncioTestCase):
    async def test_roles_quota_dedup_credentials_and_revocation(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            store = Store(directory)
            owner = store.create("ios-qa", "Owner", 14)
            other = store.create("other", "Other owner", 20)
            endpoint = "/v1/projects/ios-qa"
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=make_app(directory)), base_url="http://test") as client:
                def headers(token):
                    return {"Authorization": "Bearer " + token}
                def signed(member):
                    return headers(member["token"])
                auth = signed(owner)
                self.assertEqual((await client.get(endpoint)).status_code, 401)
                self.assertEqual((await client.get(endpoint, headers=signed(other))).status_code, 403)
                reader = (await client.post(endpoint+"/members", headers=auth, json={"member":"Reader","role":"viewer"})).json()
                writer = (await client.post(endpoint+"/members", headers=auth, json={"member":"CI","role":"writer"})).json()
                data = b"abc-1234"
                key = hashlib.sha256(data).hexdigest()
                path = endpoint + "/artifacts/" + key
                self.assertEqual((await client.put(path, headers=signed(reader), content=data)).status_code, 403)
                self.assertEqual((await client.get(endpoint+"/members",headers=signed(writer))).status_code, 403)
                self.assertEqual((await client.put(path, headers=signed(writer), content=b"bad")).status_code, 422)
                first = await client.put(path, headers=signed(writer), content=data)
                self.assertEqual(first.status_code, 201)
                second = await client.put(path, headers=signed(writer), content=data)
                self.assertEqual(second.status_code, 200)
                self.assertEqual((await client.get(path,headers=signed(reader))).content, data)
                over = b"another"
                over_path = endpoint+"/artifacts/"+hashlib.sha256(over).hexdigest()
                self.assertEqual((await client.put(over_path,headers=signed(writer),content=over)).status_code,413)
                quota = await client.patch(endpoint,headers=auth,json={"quota_bytes":20})
                self.assertEqual(quota.json()["used_bytes"], len(data))
                self.assertEqual(quota.json()["quota_bytes"], 20)
                self.assertEqual((await client.patch(endpoint,headers=auth,json={"quota_bytes":1})).status_code,400)
                self.assertEqual((await client.post(endpoint+"/members",headers=auth,json={"member":"CI","role":"viewer"})).status_code,200)
                self.assertEqual((await client.put(over_path,headers=signed(writer),content=over)).status_code,403)
                self.assertEqual((await client.request("DELETE",endpoint+"/members",headers=auth,json={"member":"Reader"})).status_code,204)
                self.assertEqual((await client.get(path,headers=signed(reader))).status_code,403)
                self.assertNotIn(owner["token"].encode(), (directory/"team.sqlite").read_bytes())

    async def test_concurrent_uploads_cannot_oversubscribe_quota(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            token = Store(directory).create("project", "Owner", 9)["token"]
            auth = {"Authorization":"Bearer "+token}
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=make_app(directory)), base_url="http://test") as client:
                async def put(data):
                    key = hashlib.sha256(data).hexdigest()
                    return (await client.put("/v1/projects/project/artifacts/"+key,headers=auth,content=data)).status_code
                result = await asyncio.gather(put(b"123456"), put(b"abcdef"))
                self.assertEqual(sorted(result),[201,413])
                status = await client.get("/v1/projects/project",headers=auth)
                self.assertEqual(status.json()["used_bytes"],6)
