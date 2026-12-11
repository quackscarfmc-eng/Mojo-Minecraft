# world_objects/clouds.mojo -- translated from world_objects/clouds.py
#
# update() wrote u_time into the shader; in this port u_time lives in the
# Globals UBO (params.w) written by shader_program.update() each frame,
# so clouds_update has nothing to push anymore.

from meshes.cloud_mesh import CloudMesh
from noise import NoiseState

struct Clouds(ImplicitlyCopyable):
    var mesh: CloudMesh

    def __init__(out self) raises:
        self.mesh = CloudMesh()

    def build(mut self, state: NoiseState) raises:
        self.mesh.create(state)

    def update(self):
        # mesh.program['u_time'] = app.time -> Globals UBO params.w
        pass

    def render(self) raises:
        self.mesh.render()
