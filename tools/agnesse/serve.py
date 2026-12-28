"""启动 check.ps1 校验过的 AgNesse Python Slim 服务器，端口参数原样传入。"""
import os
import runpy

runpy.run_path(os.environ["SE_AGNESSE_SLIM"], run_name="__main__")
