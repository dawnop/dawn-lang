cuda_tile.module @m {
  entry @res_layernorm_bf16_tail(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<f32>, %arg5: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = make_tensor_view %2, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9 = load_view_tko weak %4[%5, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xbf16>, token
    %10 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %11 = make_tensor_view %10, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %12 = make_partition_view %11 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %13, %14 = load_view_tko weak %12[%5, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xbf16>, token
    %15 = ftof %8 rounding<nearest_even> : tile<1x512xbf16> -> tile<1x512xf32>
    %16 = ftof %13 rounding<nearest_even> : tile<1x512xbf16> -> tile<1x512xf32>
    %17 = addf %15, %16 rounding<nearest_even> : tile<1x512xf32>
    %18 = reshape %17 : tile<1x512xf32> -> tile<512xf32>
    %19 = reduce %18 dim=0 identities=[0.0 : f32] : tile<512xf32> -> tile<f32> (%20: tile<f32>, %21: tile<f32>) {
      %22 = addf %20, %21 rounding<nearest_even> : tile<f32>
      yield %22 : tile<f32>
    }
    %23 = constant <f32: 257.0> : tile<f32>
    %24 = divf %19, %23 rounding<nearest_even> : tile<f32>
    %25 = reshape %24 : tile<f32> -> tile<1x1xf32>
    %26 = broadcast %25 : tile<1x1xf32> -> tile<1x512xf32>
    %27 = subf %17, %26 rounding<nearest_even> : tile<1x512xf32>
    %28 = constant <i32: 512> : tile<i32>
    %29 = muli %1, %28 : tile<i32>
    %30 = reshape %29 : tile<i32> -> tile<1x1xi32>
    %31 = broadcast %30 : tile<1x1xi32> -> tile<1x512xi32>
    %32 = iota : tile<1xi32>
    %33 = reshape %32 : tile<1xi32> -> tile<1x1xi32>
    %34 = broadcast %33 : tile<1x1xi32> -> tile<1x512xi32>
    %35 = constant <i32: 0> : tile<1x512xi32>
    %36 = muli %34, %35 : tile<1x512xi32>
    %37 = addi %31, %36 : tile<1x512xi32>
    %38 = iota : tile<512xi32>
    %39 = reshape %38 : tile<512xi32> -> tile<1x512xi32>
    %40 = addi %37, %39 : tile<1x512xi32>
    %41 = constant <i32: 257> : tile<1x512xi32>
    %42 = cmpi less_than %40, %41, signed : tile<1x512xi32> -> tile<1x512xi1>
    %43 = constant <f32: 0.0> : tile<1x512xf32>
    %44 = select %42, %27, %43 : tile<1x512xi1>, tile<1x512xf32>
    %45 = mulf %44, %44 rounding<nearest_even> : tile<1x512xf32>
    %46 = reshape %45 : tile<1x512xf32> -> tile<512xf32>
    %47 = reduce %46 dim=0 identities=[0.0 : f32] : tile<512xf32> -> tile<f32> (%48: tile<f32>, %49: tile<f32>) {
      %50 = addf %48, %49 rounding<nearest_even> : tile<f32>
      yield %50 : tile<f32>
    }
    %51 = divf %47, %23 rounding<nearest_even> : tile<f32>
    %52 = addf %51, %arg4 rounding<nearest_even> : tile<f32>
    %53 = sqrt %52 rounding<nearest_even> : tile<f32>
    %54 = constant <i32: 0> : tile<i32>
    %55 = subf %17, %26 rounding<nearest_even> : tile<1x512xf32>
    %56 = reshape %53 : tile<f32> -> tile<1x1xf32>
    %57 = broadcast %56 : tile<1x1xf32> -> tile<1x512xf32>
    %58 = divf %55, %57 rounding<nearest_even> : tile<1x512xf32>
    %59 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %60 = make_tensor_view %59, shape = [1, 257], strides = [257, 1] : tensor_view<1x257xf32, strides=[257, 1]>
    %61 = make_partition_view %60 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %62, %63 = load_view_tko weak %61[%54, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xf32>, token
    %64 = mulf %58, %62 rounding<nearest_even> : tile<1x512xf32>
    %65 = assume div_by<16>, %arg3 : tile<ptr<f32>>
    %66 = make_tensor_view %65, shape = [1, 257], strides = [257, 1] : tensor_view<1x257xf32, strides=[257, 1]>
    %67 = make_partition_view %66 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %68, %69 = load_view_tko weak %67[%54, %1] token=%0 : partition_view<tile=(1x512), padding_value = zero, tensor_view<1x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xf32>, token
    %70 = addf %64, %68 rounding<nearest_even> : tile<1x512xf32>
    %71 = assume div_by<16>, %arg5 : tile<ptr<f32>>
    %72 = make_tensor_view %71, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xf32, strides=[257, 1]>
    %73 = make_partition_view %72 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %74, %75, %76 = get_tile_block_id : tile<i32>
    %77 = store_view_tko weak %70, %73[%5, %75] token=%0 : tile<1x512xf32>, partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
